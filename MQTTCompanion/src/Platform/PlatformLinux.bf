#if BF_PLATFORM_LINUX

using System;
using System.Interop;
using System.Collections;
using System.Threading;
using System.IO;

using MQTTCommon;
using MQTTCommon.Linux;

namespace MQTTCompanion;


class PlatformLinux : PlatformOS
{
#region AUTOSTART
	const String AUTOSTART_DATA = Compiler.ReadText("assets/autostart.desktop");
	const String AUTOSTART_TARGETPATH = "~/.config/autostart";

	const String AUTOSTART_FILENAME = Compiler.ProjectName + ".desktop";

	static Result<void> EnableAutostart()
	{
		String  outFilePath = scope .(AUTOSTART_TARGETPATH);
		LinuxPathHelper.MakeAbsolute(outFilePath);

		if (Directory.CreateDirectory(outFilePath) case .Err(let err) && err != .AlreadyExists)
		{
			Log.Error(scope $"Failed to create directory at '{outFilePath}' ({err})");
			return .Err;
		}

		String exePath = scope .(256);
		Environment.GetExecutableFilePath(exePath);
		String contents = scope .(AUTOSTART_DATA.Length + exePath.Length);
		contents.AppendF(AUTOSTART_DATA, exePath);

		Path.Combine(outFilePath, AUTOSTART_FILENAME);
		if (File.WriteAllText(outFilePath, contents) case .Err)
		{
			Log.Error(scope $"Failed to write directory file '{outFilePath}'");
			return .Err;
		}

		Log.Success(scope $"Autostart created '{AUTOSTART_FILENAME}'");
		return .Ok;
	}

	static Result<void> DisableAutostart()
	{
		let outFilePath = Path.Combine(.. scope String(), AUTOSTART_TARGETPATH, AUTOSTART_FILENAME);
		LinuxPathHelper.MakeAbsolute(outFilePath);

		if (File.Delete(outFilePath) case .Err(let err))
		{
			Log.Error(scope $"Failed to delete '{AUTOSTART_FILENAME}' file ({err})");
			return .Err;
		}

		Log.Success(scope $"Autostart removed '{AUTOSTART_FILENAME}'");
		return .Ok;
	}
#endregion

	Linux.DBus* _userDbus ~ Linux.SdBusUnref(_);

	PulseAudio.pa_context* _paContext;
	PulseAudio.pa_mainloop* _paMainloop;

	append UnixSocket_IpcClient _ipcManager;

	append KeychronK4HE _keychronK4HE;

	public override IpcClientBase IPCManager => _ipcManager;

	String _ipcPath;

	public ~this()
	{
		// Don't leave the keyboard dark if we exit while the monitors are off.
		_keychronK4HE.Restore();

		if (PulseAudio.IsAvailable && _paContext != null)
		{
			PulseAudio.ContextDisconnect(_paContext);
			PulseAudio.ContextUnref(_paContext);
			PulseAudio.MainLoopFree(_paMainloop);
		}

		if (MonitorDPMS.IsAvailable)
		{
			MonitorDPMS.Shutdown();
		}
	}


	public override Result<bool, bool> HandleArg(StringView current, ref Span<String> args)
	{
		switch (current)
		{
			case "--ipc-path":
			{
				if (args.Length > 0)
				{
					_ipcPath = args[0];
					args = args.Slice(1);
					return .Ok(false);
				}
				return .Err(true);
			}
		}
		return .Err(false);
	}

	public override Result<void> Install()
	{
		Try!(EnableAutostart());
		
		return .Ok;
	}

	public override Result<void> Uninstall()
	{
		DisableAutostart().IgnoreError();

		return .Ok;
	}

	

	public override Result<void> Init()
	{
		if (!Linux.IsSystemdAvailable)
			return .Err;

		static Self s_instance = null;
		if (s_instance == null)
		{
			s_instance = this;

			if (sigaction(.SIGTERM, &sigaction_t{
				sa_flags = 0,
				sa_sigaction = null,
				sa_handler = (signum) => {
					s_instance.Shutdown();
				}
			}, null) != 0)
			{
				Log.Error("Failed to register SIGTERM handler");
				return .Err;
			}	
		}	

		if (Linux.SdBusOpenUser(&_userDbus) < 0) 
		{
			Log.Error(scope $"DBus failed to open user");
			return .Err;
		}

		if (_userDbus == null) 
		{
			Log.Error(scope $"DBus User connection is NULL");
			return .Err;
		}

		if (PulseAudio.IsAvailable)
		{
			_paMainloop = PulseAudio.MainLoopNew();
			let api = PulseAudio.MainLoopGetApi(_paMainloop);
			_paContext = PulseAudio.ContextNew(api, "volume-listener");

			PulseAudio.ContextSetStateCallback(_paContext, (ctx, userdata) => {
				switch (PulseAudio.ContextGetState(ctx))
				{
					case .Ready:
					{
						PulseAudio.OperationUnref(PulseAudio.ContextGetSinkInfoByName(ctx, PulseAudio.DefaultSink, => s_SinkInfoCB, userdata));
						PulseAudio.ContextSetSubscribeCallback(ctx, (ctx, t, idx, userdata) => {
							PulseAudio.OperationUnref(
								PulseAudio.ContextGetSinkInfoByIndex(ctx, idx, => s_SinkInfoCB, userdata)
							);
						}, userdata);
						PulseAudio.OperationUnref(PulseAudio.ContextSetSubscribeCallback(ctx, .Sink, null, null));
					}

					default:
						//Log.Trace((.)ctx);
				}

			}, Internal.UnsafeCastToPtr(this));

			PulseAudio.ContextConnect(_paContext, null, .NoFlags, null);
		}
		else 
		{
			Log.Warning("PulseAudio not available, volume controls won't work");
		}

		if (_ipcManager.Init(_ipcPath) case .Err)
		{
			Log.Error("Failed to init IPC manager");
			return .Err;
		}

		if (MonitorDPMS.IsAvailable)
		{
			MonitorDPMS.sOnMonitorPowerChange.Add(new (on) => {
				SendServerCommand(.MonitorState(on)).IgnoreError();
				_keychronK4HE.SetBacklight(on);
			});

			MonitorDPMS.Init().IgnoreError();
		}
		
		return .Ok;
	}

	void SinkInfoCallback(PulseAudio.pa_context context, PulseAudio.pa_sink_info* i, c_int eol)
	{
		if (i.state != .Running)
			return;

		readonly double volume = i.mute == 0 ? (PulseAudio.CVolumeAvg(&i.volume) * 100.0 / PulseAudio.VOLUME_NORM) : 0;
		SendServerCommand(.AudioVolumeChanged((.)Math.Round(volume))).IgnoreError();
	}

	static void s_SinkInfoCB(PulseAudio.pa_context context, PulseAudio.pa_sink_info* i, c_int eol, void* userdata)
	{
		if (eol > 0 || i == null)
			return;

		let _this = (Self)Internal.UnsafeCastToObject(userdata);
		_this.SinkInfoCallback(context, i, eol);
	}

	public override void Update()
	{
		int32 r;
		while ((r = Linux.SdBusProcess(_userDbus, null)) > 0) 
		{ }
		if (r < 0)
			Log.Error(scope $"DBus user process failed ({r})");

		Linux.SdBusWait(_userDbus, 500);
		
		if (PulseAudio.IsAvailable)
		{
			while (PulseAudio.MainLoopIterate(_paMainloop, 0, ?) > 0)
			{
				NOP!();
			}
		}

		if (MonitorDPMS.IsAvailable)
			MonitorDPMS.Update(.FromMilliseconds(200));
	}

	public override Result<void> MonitorPowerSave()
	{
		return SdBusCallArgs(_userDbus, "org.kde.kglobalaccel", "/component/org_kde_powerdevil", "org.kde.kglobalaccel.Component", "invokeShortcut", null, "s", "Turn Off Screen".CStr());
	}

	public override Result<void> LockWorkstation()
	{
		return SdBusCall(_userDbus, "org.freedesktop.ScreenSaver", "/ScreenSaver", "org.freedesktop.ScreenSaver", "Lock", null);
	}

	public override Result<void> ToggleAudioMute()
	{
		return SdBusCallArgs(_userDbus, "org.kde.kglobalaccel", "/component/kmix", "org.kde.kglobalaccel.Component", "invokeShortcut", null, "s", "mute".CStr());
	}

	static Result<void> ForEachDBusListName(Linux.DBus* dbus, delegate bool(StringView name) forEach)
	{	
		Linux.DBusMsg* responseMsg = null;
		Try!(SdBusCall(dbus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames", &responseMsg));
		defer Linux.SdBusMessageUnref(responseMsg);

		if (Linux.SdBusMessageEnterContainer(responseMsg, .Array, "s") < 0)
		{
			return .Err;
		}

		c_char* name = null;
		c_int r = 0;
		int count = 0;
		while ((r = Linux.SdBusMessageReadBasic(responseMsg, .String, &name)) > 0)
		{
			count++;
			StringView nameView = .(name);
			if (forEach(nameView) == false)
				break;
		}

		Linux.SdBusMessageExitContainer(responseMsg);

		if (r < 0)
		{
			Log.Error(scope $"Error occured while enumerating DBus ListNames ({r}) enumerated: {count}");
		}

		if (count == 0 && r < 0)
			return .Err;

		return .Ok;	
	}

	enum ePlaybackStatus
	{
		Playing,
		Paused,
		Stopped
	}

	Result<void> ForEachMediaPlayer(delegate bool(StringView name, ePlaybackStatus status) forEach)
	{
		return ForEachDBusListName(_userDbus, scope (name) => {
			const String MPRIS_PREFIX = "org.mpris.MediaPlayer2";
			if (!name.StartsWith(MPRIS_PREFIX))
				return true;

			Linux.DBusErr error = default;
			c_char* playbackStatus = null; 
			if (SdBusGetPropertyString(_userDbus, 
				name.Ptr, 
				"/org/mpris/MediaPlayer2", 
				"org.mpris.MediaPlayer2.Player", 
				"PlaybackStatus", 
				&error,
				&playbackStatus) < 0) 
			{
				let errMsg = StringView(error.message);
				Log.Error(scope $"DBus Failed to retrieve PlaybackStatus for '{name}' ({errMsg})");
				Linux.SdBusErrorFree(&error);
				return true;
			}

			StringView statusView = .(playbackStatus);
			ePlaybackStatus status;
			if (statusView.CompareTo("Playing", true) == 0)
				status = .Playing;
			else if (statusView.CompareTo("Paused", true) == 0)
				status = .Paused;
			else
				status = .Stopped;

			return forEach(name, status);
		});
	}

	public override Result<void> MediaControl(eMediaControl control)
	{
		let methodName = (String){
			String tmp;
			switch (control)
			{
				case .Pause: tmp = "Pause";
				case .Next: tmp = "Next";
				case .Prev: tmp = "Previous";
			}
			tmp
		};

		return ForEachMediaPlayer(scope (name, status) => {
			if (status != .Playing)
				return true;

			Linux.DBusErr error = default;
			if (Linux.SdBusCallMethod(_userDbus, name.Ptr, "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", methodName.CStr(), &error, null, "") < 0)
			{
				let errMsg = StringView(error.message);
				Log.Error(scope $"DBus Failed to call {methodName} on '{name}'. ({errMsg})");
				Linux.SdBusErrorFree(&error);
				return true;
			}
			
			return true;
		});
	}

	public override Result<void> SendNotification(StringView title, StringView text)
	{
		const String APP = Compiler.ProjectName;

		return SdBusCallArgs(_userDbus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify", null, "susssasa{sv}i", 
			APP.CStr(), 0, "".CStr(), title.ToScopeCStr!(), text.ToScopeCStr!(), null, 0, -1
		);
	}

	public override Result<void> SetAudioVolume(uint32 value)
	{
		if (!PulseAudio.IsAvailable || _paContext == null)
			return .Err;

		PulseAudio.pa_cvolume vol = default;
		PulseAudio.CVolumeSet(&vol, 2, (uint32)(PulseAudio.VOLUME_NORM * (value / 100f)));

		let op = PulseAudio.ContextSetSinkVolumeByName(_paContext, PulseAudio.DefaultSink, &vol, null, null);
		if (op == null)
			return .Err;

		PulseAudio.OperationUnref(op);

		return .Ok;
	}
}

#endif // BF_PLATFORM_LINUX