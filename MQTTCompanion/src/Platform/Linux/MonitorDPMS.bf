// Listens for monitor power-save enter/leave EVENTS on Wayland and reports
// state changes through MQTTCommon.Log (Log.bf must be part of the project;
// Log.Init(true, false) is called in Main to attach the console sink).
// Speaks TWO protocols and auto-selects whichever the compositor advertises:
//
//   * org_kde_kwin_dpms (plasma-wayland-protocols)
//       -> KDE Plasma / KWin Wayland sessions
//       -> full DPMS ladder: on / standby / suspend / off,
//          plus per-output `supported` flag and atomic `done` commits
//   * zwlr_output_power_management_unstable_v1
//       -> wlroots compositors: Sway, Hyprland, river, Wayfire, labwc, ...
//       -> binary on / off
//
// Event-driven and NON-BLOCKING: instead of wl_display_dispatch() (which
// blocks until the compositor sends something), the main loop uses the
// libwayland prepare_read / poll / read_events / dispatch_pending pattern
// with a bounded poll timeout. The loop body therefore runs at least every
// kTickMs even when no events arrive — the marked spot in Main is where any
// other periodic work can be interleaved.
//
// NOT covered: GNOME (Mutter implements neither protocol) and X11 sessions.
//
// Everything wayland-scanner would normally generate (wl_interface /
// wl_message tables, request marshalling) is hand-written below, so the only
// link dependency is libwayland-client. Marshalling uses
// wl_proxy_marshal_array_flags (argument array instead of C varargs — much
// safer FFI). That symbol requires libwayland >= 1.20 (distros from ~2022).
//
// Build: BeefConsoleApplication project containing this file + Log.bf, with:
//     [Configs.Debug.Linux64]
//     OtherLinkFlags = "$(LinkFlags) -lwayland-client"
//     [Configs.Release.Linux64]
//     OtherLinkFlags = "$(LinkFlags) -lwayland-client"
//
// Log messages emitted (message part, one per event):
//     protocol <kde-dpms|wlr-output-power>   [Success] selected backend
//     output <connector> <on|standby|suspend|off>   [Info]
//     state <on|off>                         [Info] initial aggregate
//     powersave enter / powersave leave      [Info]
//     per-output problems                    [Warning]
//     connection/setup failures              [Error]
//
// Test on KDE Plasma (Wayland):
//     kscreen-doctor --dpms off      # then --dpms on, or let the screen blank

using System;
using System.Collections;
using MQTTCommon;


namespace MQTTCompanion;

class MonitorDPMS
{
	// =============================================================
	// libwayland-client + poll(2) FFI
	// =============================================================

	// All wayland objects are wl_proxy* under the hood (wl_display too).
	public struct WlProxy {}

	// Matches <wayland-util.h>
	[CRepr]
	public struct WlMessage
	{
		public char8* mName;
		public char8* mSignature;
		public WlInterface** mTypes;
	}

	[CRepr]
	public struct WlInterface
	{
		public char8* mName;
		public int32 mVersion;
		public int32 mMethodCount;
		public WlMessage* mMethods;
		public int32 mEventCount;
		public WlMessage* mEvents;
	}

	// union wl_argument — every marshalled argument is one 8-byte slot.
	[CRepr, Union]
	public struct WlArgument
	{
		public int32 i;
		public uint32 u;
		public char8* s;
		public void* o;
	}

	[StaticInitPriority(100), AlwaysInclude]
	static class AllowFail
	{
		static this()
		{
			IsAvailable = true;
			Runtime.AddErrorHandler(new (stage, error) => {

				if (stage != .PreFail)
					return .ContinueFailure;

				if (let loadErr = error as Runtime.LoadSharedLibraryError)
				{
					if (loadErr.mPath == WAYLAND_CLIENT_LIB)
					{
						IsAvailable = false;
						return .Ignore;
					}
				}

				return .ContinueFailure;
			});
		}
	}

	const String WAYLAND_CLIENT_LIB = "libwayland-client.so.0";
	public static bool IsAvailable
	{
		get;
		private set;
	}

	[Import(WAYLAND_CLIENT_LIB), CLink] static extern WlProxy* wl_display_connect(char8* name);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern void wl_display_disconnect(WlProxy* display);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern int32 wl_display_roundtrip(WlProxy* display);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern int32 wl_display_flush(WlProxy* display);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern int32 wl_display_get_fd(WlProxy* display);
	// Non-blocking dispatch machinery:
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern int32 wl_display_prepare_read(WlProxy* display);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern int32 wl_display_read_events(WlProxy* display);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern void wl_display_cancel_read(WlProxy* display);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern int32 wl_display_dispatch_pending(WlProxy* display);

	[Import(WAYLAND_CLIENT_LIB), CLink] static extern uint32 wl_proxy_get_version(WlProxy* proxy);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern int32 wl_proxy_add_listener(WlProxy* proxy,
		void* implementation, void* data);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern void wl_proxy_destroy(WlProxy* proxy);
	[Import(WAYLAND_CLIENT_LIB), CLink] static extern WlProxy* wl_proxy_marshal_array_flags(WlProxy* proxy,
		uint32 opcode, WlInterface* iface, uint32 version, uint32 flags,
		WlArgument* args);

	const uint32 WL_MARSHAL_FLAG_DESTROY = 1;

	// poll(2)
	[CRepr]
	struct PollFd
	{
		public int32 mFd;
		public int16 mEvents;
		public int16 mRevents;
	}

	const int16 POLLIN  = 0x001;
	const int16 POLLERR = 0x008;
	const int16 POLLHUP = 0x010;

	[CLink] static extern int32 poll(PollFd* fds, uint nfds, int32 timeoutMs);

	// =============================================================
	// Hand-written interface tables
	// (what wayland-scanner would generate; signatures must match the
	//  protocol XML exactly, since libwayland uses them to unmarshal)
	// =============================================================

	static WlInterface*[8] sNullTypes; // zero-init == all null

	// --- wl_registry (core, version 1) ---
	static WlMessage[1] sRegistryMethods;   // bind(usun)
	static WlMessage[2] sRegistryEvents;    // global(usu), global_remove(u)
	static WlInterface sRegistryIface;

	// --- wl_output (core; bound up to v4 for the `name` event) ---
	static WlMessage[1] sOutputMethods;     // release() since v3
	static WlMessage[6] sOutputEvents;      // geometry,mode,done,scale,name,description
	static WlInterface sOutputIface;

	// --- org_kde_kwin_dpms_manager (plasma-wayland-protocols, v1) ---
	static WlInterface*[2] sKdeGetTypes;    // [org_kde_kwin_dpms, wl_output]
	static WlMessage[1] sKdeManagerMethods; // get(no)
	static WlInterface sKdeManagerIface;

	// --- org_kde_kwin_dpms (v1) ---
	static WlMessage[2] sKdeDpmsMethods;    // set(u), release()
	static WlMessage[3] sKdeDpmsEvents;     // supported(u), mode(u), done()
	static WlInterface sKdeDpmsIface;

	// --- zwlr_output_power_manager_v1 (v1) ---
	static WlInterface*[2] sWlrGetTypes;    // [zwlr_output_power_v1, wl_output]
	static WlMessage[2] sWlrManagerMethods; // get_output_power(no), destroy()
	static WlInterface sWlrManagerIface;

	// --- zwlr_output_power_v1 (v1) ---
	static WlMessage[2] sWlrPowerMethods;   // set_mode(u), destroy()
	static WlMessage[2] sWlrPowerEvents;    // mode(u), failed()
	static WlInterface sWlrPowerIface;

	static void InitInterfaces()
	{
		WlInterface** nulls = &sNullTypes[0];

		sRegistryMethods[0] = .{ mName = "bind", mSignature = "usun", mTypes = nulls };
		sRegistryEvents[0]  = .{ mName = "global", mSignature = "usu", mTypes = nulls };
		sRegistryEvents[1]  = .{ mName = "global_remove", mSignature = "u", mTypes = nulls };
		sRegistryIface = .{ mName = "wl_registry", mVersion = 1,
			mMethodCount = 1, mMethods = &sRegistryMethods[0],
			mEventCount = 2, mEvents = &sRegistryEvents[0] };

		sOutputMethods[0] = .{ mName = "release", mSignature = "3", mTypes = nulls };
		sOutputEvents[0] = .{ mName = "geometry", mSignature = "iiiiissi", mTypes = nulls };
		sOutputEvents[1] = .{ mName = "mode", mSignature = "uiii", mTypes = nulls };
		sOutputEvents[2] = .{ mName = "done", mSignature = "2", mTypes = nulls };
		sOutputEvents[3] = .{ mName = "scale", mSignature = "2i", mTypes = nulls };
		sOutputEvents[4] = .{ mName = "name", mSignature = "4s", mTypes = nulls };
		sOutputEvents[5] = .{ mName = "description", mSignature = "4s", mTypes = nulls };
		sOutputIface = .{ mName = "wl_output", mVersion = 4,
			mMethodCount = 1, mMethods = &sOutputMethods[0],
			mEventCount = 6, mEvents = &sOutputEvents[0] };

		// KDE / KWin
		sKdeGetTypes[0] = &sKdeDpmsIface;
		sKdeGetTypes[1] = &sOutputIface;
		sKdeManagerMethods[0] = .{ mName = "get", mSignature = "no",
			mTypes = &sKdeGetTypes[0] };
		sKdeManagerIface = .{ mName = "org_kde_kwin_dpms_manager", mVersion = 1,
			mMethodCount = 1, mMethods = &sKdeManagerMethods[0],
			mEventCount = 0, mEvents = null };

		sKdeDpmsMethods[0] = .{ mName = "set", mSignature = "u", mTypes = nulls };
		sKdeDpmsMethods[1] = .{ mName = "release", mSignature = "", mTypes = nulls };
		sKdeDpmsEvents[0] = .{ mName = "supported", mSignature = "u", mTypes = nulls };
		sKdeDpmsEvents[1] = .{ mName = "mode", mSignature = "u", mTypes = nulls };
		sKdeDpmsEvents[2] = .{ mName = "done", mSignature = "", mTypes = nulls };
		sKdeDpmsIface = .{ mName = "org_kde_kwin_dpms", mVersion = 1,
			mMethodCount = 2, mMethods = &sKdeDpmsMethods[0],
			mEventCount = 3, mEvents = &sKdeDpmsEvents[0] };

		// wlroots
		sWlrGetTypes[0] = &sWlrPowerIface;
		sWlrGetTypes[1] = &sOutputIface;
		sWlrManagerMethods[0] = .{ mName = "get_output_power", mSignature = "no",
			mTypes = &sWlrGetTypes[0] };
		sWlrManagerMethods[1] = .{ mName = "destroy", mSignature = "", mTypes = nulls };
		sWlrManagerIface = .{ mName = "zwlr_output_power_manager_v1", mVersion = 1,
			mMethodCount = 2, mMethods = &sWlrManagerMethods[0],
			mEventCount = 0, mEvents = null };

		sWlrPowerMethods[0] = .{ mName = "set_mode", mSignature = "u", mTypes = nulls };
		sWlrPowerMethods[1] = .{ mName = "destroy", mSignature = "", mTypes = nulls };
		sWlrPowerEvents[0] = .{ mName = "mode", mSignature = "u", mTypes = nulls };
		sWlrPowerEvents[1] = .{ mName = "failed", mSignature = "", mTypes = nulls };
		sWlrPowerIface = .{ mName = "zwlr_output_power_v1", mVersion = 1,
			mMethodCount = 2, mMethods = &sWlrPowerMethods[0],
			mEventCount = 2, mEvents = &sWlrPowerEvents[0] };
	}

	// =============================================================
	// Listener vtables (arrays of C function pointers, in event order)
	// =============================================================

	[CRepr]
	struct RegistryListener
	{
		public function void(void* data, WlProxy* reg, uint32 name,
			char8* iface, uint32 version) mGlobal;
		public function void(void* data, WlProxy* reg, uint32 name) mGlobalRemove;
	}

	[CRepr]
	struct OutputListener
	{
		public function void(void* d, WlProxy* o, int32 x, int32 y,
			int32 physW, int32 physH, int32 subpixel,
			char8* make, char8* model, int32 transform) mGeometry;
		public function void(void* d, WlProxy* o, uint32 flags,
			int32 w, int32 h, int32 refresh) mMode;
		public function void(void* d, WlProxy* o) mDone;
		public function void(void* d, WlProxy* o, int32 factor) mScale;
		public function void(void* d, WlProxy* o, char8* name) mName;
		public function void(void* d, WlProxy* o, char8* description) mDescription;
	}

	[CRepr]
	struct KdeDpmsListener
	{
		public function void(void* d, WlProxy* p, uint32 supported) mSupported;
		public function void(void* d, WlProxy* p, uint32 mode) mMode;
		public function void(void* d, WlProxy* p) mDone;
	}

	[CRepr]
	struct WlrPowerListener
	{
		public function void(void* d, WlProxy* p, uint32 mode) mMode;
		public function void(void* d, WlProxy* p) mFailed;
	}

	static RegistryListener sRegistryListener;
	static OutputListener sOutputListener;
	static KdeDpmsListener sKdeDpmsListener;
	static WlrPowerListener sWlrPowerListener;

	static void InitListeners()
	{
		sRegistryListener.mGlobal = => OnGlobal;
		sRegistryListener.mGlobalRemove = => OnGlobalRemove;

		sOutputListener.mGeometry = => OnOutputGeometry;
		sOutputListener.mMode = => OnOutputMode;
		sOutputListener.mDone = => OnOutputDone;
		sOutputListener.mScale = => OnOutputScale;
		sOutputListener.mName = => OnOutputName;
		sOutputListener.mDescription = => OnOutputDescription;

		sKdeDpmsListener.mSupported = => OnKdeSupported;
		sKdeDpmsListener.mMode = => OnKdeMode;
		sKdeDpmsListener.mDone = => OnKdeDone;

		sWlrPowerListener.mMode = => OnWlrMode;
		sWlrPowerListener.mFailed = => OnWlrFailed;
	}

	// =============================================================
	// State
	// =============================================================

	// Committed mode uses the KDE/DPMS ladder for both protocols:
	const int32 MODE_UNKNOWN = -1;
	const int32 MODE_ON      = 0;
	const int32 MODE_STANDBY = 1;
	const int32 MODE_SUSPEND = 2;
	const int32 MODE_OFF     = 3;

	class Output
	{
		public WlProxy* mWlOutput;
		public WlProxy* mCtl;            // org_kde_kwin_dpms OR zwlr_output_power_v1
		public uint32 mGlobalName;       // registry name, for global_remove
		public int32 mMode = MODE_UNKNOWN;
		// KDE double-buffered state, committed on `done`:
		public bool mPendSupported = true;
		public int32 mPendMode = MODE_UNKNOWN;
		public append String mName;
	}

	static WlProxy* sDisplay;
	static WlProxy* sRegistry;
	static WlProxy* sKdeManager;
	static WlProxy* sWlrManager;
	static List<Output> sOutputs = new .() ~ DeleteContainerAndItems!(_);

	public static Event<delegate void(bool on)> sOnMonitorPowerChange ~ _.Dispose();

	static bool sHaveState = false;  // suppress aggregate logs during startup
	static bool sPowerSave = false;

	static StringView ModeStr(int32 mode)
	{
		switch (mode)
		{
		case MODE_ON:      return "on";
		case MODE_STANDBY: return "standby";
		case MODE_SUSPEND: return "suspend";
		case MODE_OFF:     return "off";
		default:           return "unknown";
		}
	}

	// power_save := at least one output with known mode, and none "on"
	static void Recompute()
	{
		bool anyKnown = false, allSaving = true;
		for (let o in sOutputs)
		{
			if (o.mMode == MODE_UNKNOWN)
				continue;
			anyKnown = true;
			if (o.mMode == MODE_ON)
				allSaving = false;
		}
		bool save = anyKnown && allSaving;

		if (!sHaveState)
		{
			sPowerSave = save;
			return;
		}
		if (save == sPowerSave)
			return;
		sPowerSave = save;

		if (sOnMonitorPowerChange.HasListeners)
			sOnMonitorPowerChange(!sPowerSave);
	}

	static void CommitMode(Output o, int32 newMode)
	{
		if (newMode == o.mMode)
			return;
		o.mMode = newMode;
		Log.Info(scope $"output {o.mName} {ModeStr(newMode)}");
		Recompute();
	}

	// =============================================================
	// Marshalling wrappers (the inlines wayland-scanner would emit)
	// =============================================================

	static WlProxy* GetRegistry(WlProxy* display)
	{
		WlArgument[1] args = default; // new_id slot, filled by libwayland
		return wl_proxy_marshal_array_flags(display, 1 /*get_registry*/,
			&sRegistryIface, wl_proxy_get_version(display), 0, &args[0]);
	}

	static WlProxy* RegistryBind(uint32 name, WlInterface* iface, uint32 version)
	{
		WlArgument[4] args = default;
		args[0].u = name;
		args[1].s = iface.mName;
		args[2].u = version;
		args[3].o = null; // new_id
		return wl_proxy_marshal_array_flags(sRegistry, 0 /*bind*/,
			iface, version, 0, &args[0]);
	}

	static void AttachControl(Output o)
	{
		if (o.mCtl != null)
			return;
		WlArgument[2] args = default;
		args[0].o = null;        // new_id
		args[1].o = o.mWlOutput; // which output

		if (sKdeManager != null)
		{
			o.mCtl = wl_proxy_marshal_array_flags(sKdeManager, 0 /*get*/,
				&sKdeDpmsIface, wl_proxy_get_version(sKdeManager), 0, &args[0]);
			wl_proxy_add_listener(o.mCtl, &sKdeDpmsListener,
				Internal.UnsafeCastToPtr(o));
		}
		else if (sWlrManager != null)
		{
			o.mCtl = wl_proxy_marshal_array_flags(sWlrManager,
				0 /*get_output_power*/, &sWlrPowerIface,
				wl_proxy_get_version(sWlrManager), 0, &args[0]);
			wl_proxy_add_listener(o.mCtl, &sWlrPowerListener,
				Internal.UnsafeCastToPtr(o));
		}
	}

	static void DestroyControl(Output o)
	{
		if (o.mCtl == null)
			return;
		WlArgument[1] args = default;
		// Both protocols: destructor is opcode 1 (release / destroy).
		// WL_MARSHAL_FLAG_DESTROY sends the request AND frees the proxy.
		wl_proxy_marshal_array_flags(o.mCtl, 1, null,
			wl_proxy_get_version(o.mCtl), WL_MARSHAL_FLAG_DESTROY, &args[0]);
		o.mCtl = null;
	}

	// =============================================================
	// Event handlers
	// =============================================================

	static void OnGlobal(void* data, WlProxy* reg, uint32 name,
						char8* iface, uint32 version)
	{
		
		if (String.Equals(iface, "wl_output"))
		{
			let o = new Output();
			o.mGlobalName = name;
			o.mName.AppendF("output-{}", sOutputs.Count);
			uint32 v = Math.Min(version, 4);
			o.mWlOutput = RegistryBind(name, &sOutputIface, v);
			wl_proxy_add_listener(o.mWlOutput, &sOutputListener,
				Internal.UnsafeCastToPtr(o));
			sOutputs.Add(o);
			AttachControl(o); // no-op until a manager is bound
		}
		else if (String.Equals(iface, "org_kde_kwin_dpms_manager"))
		{
			sKdeManager = RegistryBind(name, &sKdeManagerIface, 1);
			for (let o in sOutputs)
				AttachControl(o);
		}
		else if (String.Equals(iface, "zwlr_output_power_manager_v1"))
		{
			sWlrManager = RegistryBind(name, &sWlrManagerIface, 1);
			for (let o in sOutputs)
				AttachControl(o);
		}
	}

	static void OnGlobalRemove(void* data, WlProxy* reg, uint32 name)
	{
		for (let o in sOutputs)
		{
			if (o.mGlobalName != name)
				continue;
			Log.Info(scope $"output {o.mName} removed");
			DestroyControl(o);
			wl_proxy_destroy(o.mWlOutput);
			sOutputs.Remove(o);
			delete o;
			Recompute();
			return;
		}
	}

	// ---- KDE: supported/mode are double-buffered, applied on done ----

	static void OnKdeSupported(void* data, WlProxy* dpms, uint32 supported)
	{
		let o = (Output)Internal.UnsafeCastToObject(data);
		o.mPendSupported = supported != 0;
	}

	static void OnKdeMode(void* data, WlProxy* dpms, uint32 mode)
	{
		let o = (Output)Internal.UnsafeCastToObject(data);
		// org_kde_kwin_dpms.mode: On=0, Standby=1, Suspend=2, Off=3 —
		// same ladder as our MODE_* constants.
		o.mPendMode = (mode <= 3) ? (int32)mode : MODE_UNKNOWN;
	}

	static void OnKdeDone(void* data, WlProxy* dpms)
	{
		let o = (Output)Internal.UnsafeCastToObject(data);
		if (!o.mPendSupported)
		{
			if (o.mMode != MODE_UNKNOWN)
				Log.Warning(scope $"output {o.mName}: DPMS not supported");
			CommitMode(o, MODE_UNKNOWN);
			return;
		}
		CommitMode(o, o.mPendMode);
	}

	// ---- wlroots: single mode event, committed immediately ----

	static void OnWlrMode(void* data, WlProxy* power, uint32 mode)
	{
		let o = (Output)Internal.UnsafeCastToObject(data);
		// zwlr mode: off=0, on=1 — map onto the DPMS ladder.
		CommitMode(o, (mode == 1) ? MODE_ON : MODE_OFF);
	}

	static void OnWlrFailed(void* data, WlProxy* power)
	{
		let o = (Output)Internal.UnsafeCastToObject(data);
		Log.Warning(scope $"output {o.mName}: power management control failed (output gone or unsupported)");
		DestroyControl(o);
		CommitMode(o, MODE_UNKNOWN);
	}

	// ---- wl_output: only care about `name`; must still fill the vtable ----

	static void OnOutputName(void* data, WlProxy* output, char8* name)
	{
		let o = (Output)Internal.UnsafeCastToObject(data);
		o.mName..Clear().Append(name);
	}

	static void OnOutputGeometry(void* d, WlProxy* o, int32 x, int32 y,
		int32 pw, int32 ph, int32 sp, char8* make, char8* model, int32 tr) {}
	static void OnOutputMode(void* d, WlProxy* o, uint32 f,
		int32 w, int32 h, int32 r) {}
	static void OnOutputDone(void* d, WlProxy* o) {}
	static void OnOutputScale(void* d, WlProxy* o, int32 factor) {}
	static void OnOutputDescription(void* d, WlProxy* o, char8* desc) {}

	// =============================================================
	// Non-blocking event pump
	// =============================================================

	// Pumps the Wayland connection, waiting at most `timeoutMs` for new
	// events (0 = return immediately). This is libwayland's documented
	// prepare_read / read_events / dispatch_pending pattern — the
	// non-blocking replacement for wl_display_dispatch().
	// Returns false when the connection is lost.
	static bool PumpEvents(int32 timeoutMs)
	{
		// Dispatch anything already sitting in the queue; prepare_read
		// only succeeds once the queue is empty.
		while (wl_display_prepare_read(sDisplay) != 0)
		{
			if (wl_display_dispatch_pending(sDisplay) < 0)
				return false;
		}

		// Flush our outgoing requests (attach on hotplug, destructors...)
		wl_display_flush(sDisplay);

		PollFd pfd = .{ mFd = wl_display_get_fd(sDisplay),
			mEvents = POLLIN, mRevents = 0 };
		int32 r = poll(&pfd, 1, timeoutMs);

		if (r > 0 && (pfd.mRevents & POLLIN) != 0)
		{
			if (wl_display_read_events(sDisplay) < 0)
				return false;
		}
		else
		{
			// Timeout, EINTR, or error: must always balance prepare_read.
			wl_display_cancel_read(sDisplay);
			if (r > 0 && (pfd.mRevents & (POLLERR | POLLHUP)) != 0)
				return false;
		}

		return wl_display_dispatch_pending(sDisplay) >= 0;
	}

	public static Result<void> Init()
	{
		InitInterfaces();
		InitListeners();
		Try!(ConnectWaylandDisplay());
		return .Ok;
	}

	static Result<void> ConnectWaylandDisplay()
	{
		if (sDisplay != null)
		{
			wl_display_disconnect(sDisplay);
			sDisplay = null;
		}

		sDisplay = wl_display_connect(null);
		if (sDisplay == null)
		{
			Log.Error("cannot connect to Wayland display (is WAYLAND_DISPLAY set?)");
			return .Err;
		}

		sRegistry = GetRegistry(sDisplay);
		wl_proxy_add_listener(sRegistry, &sRegistryListener, null);

		// Startup uses two blocking roundtrips on purpose — there is
		// nothing else to do before the initial state is known.
		// Roundtrip 1: collect globals. Roundtrip 2: initial supported/
		// mode/done (KDE) or mode (wlr) and wl_output name events —
		// these already log "output <name> <mode>" lines.
		wl_display_roundtrip(sDisplay);
		if (sKdeManager == null && sWlrManager == null)
		{
			Log.Error("compositor supports neither org_kde_kwin_dpms_manager nor zwlr_output_power_manager_v1 (supported: KDE Plasma Wayland, Sway, Hyprland, river, ...; not supported: GNOME, X11)");
			wl_display_disconnect(sDisplay);
			return .Err;
		}
		Log.Success(sKdeManager != null ? "protocol kde-dpms" : "protocol wlr-output-power");
		wl_display_roundtrip(sDisplay);

		Recompute();        // settle aggregate silently
		sHaveState = true;  // …then arm enter/leave logging

		return .Ok;
	}

	public static void Update(TimeSpan tickTime)
	{
		int32 timeMs = (.)tickTime.TotalMilliseconds;
		if (!PumpEvents(timeMs)) 
		{
			ConnectWaylandDisplay().IgnoreError();
		}
	}

	public static void Shutdown()
	{
		wl_display_disconnect(sDisplay);
	}	

	// =============================================================

	/*public static int Main(String[] args)
	{
		InitInterfaces();
		InitListeners();

		sDisplay = wl_display_connect(null);
		if (sDisplay == null)
		{
			Log.Error("cannot connect to Wayland display (is WAYLAND_DISPLAY set?)");
			return 1;
		}

		sRegistry = GetRegistry(sDisplay);
		wl_proxy_add_listener(sRegistry, &sRegistryListener, null);

		// Startup uses two blocking roundtrips on purpose — there is
		// nothing else to do before the initial state is known.
		// Roundtrip 1: collect globals. Roundtrip 2: initial supported/
		// mode/done (KDE) or mode (wlr) and wl_output name events —
		// these already log "output <name> <mode>" lines.
		wl_display_roundtrip(sDisplay);
		if (sKdeManager == null && sWlrManager == null)
		{
			Log.Error("compositor supports neither org_kde_kwin_dpms_manager nor zwlr_output_power_manager_v1 (supported: KDE Plasma Wayland, Sway, Hyprland, river, ...; not supported: GNOME, X11)");
			wl_display_disconnect(sDisplay);
			return 1;
		}
		Log.Success(sKdeManager != null ? "protocol kde-dpms" : "protocol wlr-output-power");
		wl_display_roundtrip(sDisplay);

		Recompute();        // settle aggregate silently
		sHaveState = true;  // …then arm enter/leave logging
		Log.Info(scope $"state {(sPowerSave ? "off" : "on")}");

		// Non-blocking main loop: PumpEvents returns after at most
		// kTickMs whether or not anything happened.
		while (true)
		{
			if (!PumpEvents(kTickMs))
			{
				Log.Error("Wayland connection lost");
				break;
			}

			// ------------------------------------------------------
			// This point is reached at least every kTickMs (250 ms):
			// interleave any other periodic work here. Use
			// PumpEvents(0) instead if you need a pure non-waiting
			// poll inside a busier loop.
			// ------------------------------------------------------
		}

		wl_display_disconnect(sDisplay);
		return 1;
	}*/
}