#if BF_PLATFORM_LINUX

using System;
using System.Interop;
using System.Collections;
using System.IO;

using MQTTCommon;
using MQTTCommon.Linux;

namespace MQTTStatus;

class PlatformLinux : PlatformOS
{
#region SYSTEMD_SERVICE

	const String SYSTEMD_SERVICE_FILE_CONTENTS = Compiler.ReadText("assets/systemd.service");
	const String SYSTEMD_SERVICE_TARGET_PATH = $"/etc/systemd/system/{Compiler.ProjectName}.service";

	public static Result<void> InstallSystemdService()
	{
		String exePath = scope .(256);
		Environment.GetExecutableFilePath(exePath);
		let directoryPath = Path.GetDirectoryPath(exePath, .. scope .());
		let contents = new:ScopedAlloc! String(SYSTEMD_SERVICE_FILE_CONTENTS.Length + exePath.Length);
		contents.AppendF(SYSTEMD_SERVICE_FILE_CONTENTS, exePath, directoryPath);

		UnbufferedFileStream fs = scope UnbufferedFileStream();
		if (fs.Open(SYSTEMD_SERVICE_TARGET_PATH, FileMode.Create, .Write) case .Err(let err))
		{
			Log.Error(scope $"Failed to open service file for writing at '{SYSTEMD_SERVICE_TARGET_PATH}' ({err})");
			return .Err;
		}

		if (fs.TryWrite(.((uint8*)contents.Ptr, contents.Length)) case .Err)
		{
			Log.Error(scope $"Failed to write to service file");
			return .Err;
		}	

		Log.Success("Successfully created service file");
		return .Ok;
	}

	public static Result<void> UninstallSystemdService()
	{
		if (File.Delete(SYSTEMD_SERVICE_TARGET_PATH) case .Err(let err))
		{
			Log.Error(scope $"Failed to delete '{SYSTEMD_SERVICE_TARGET_PATH}' ({err})");
			return .Err;
		}

		return .Ok;
	}

#endregion SYSTEMD_SERICE


	const String LOGIND_SERVICE = "org.freedesktop.login1";
	const String SEAT_PATH = "/org/freedesktop/login1/seat/seat0";
	const String SESSION_IFACE = "org.freedesktop.login1.Session";

	const int F_DUPFD_CLOEXEC = 1030;

	[CLink]
	static extern c_int fcntl(c_int fd, c_int op, ...);

	[CLink]
	static extern c_int close(c_int fd);

	Linux.DBus* _systemDbus ~ Linux.SdBusUnref(_);
	Linux.DBusSlot* _shutdownSlot ~ SdBusSlotUnref(_);
	Linux.DBusSlot* _sleepSlot ~ SdBusSlotUnref(_);

	append UnixSocket_IpcServer _ipcManager;

	public override IpcServerBase IPCManager => _ipcManager;

	public override Result<void> Install()
	{
		Try!(InstallSystemdService());
		return .Ok;
	}

	public override Result<void> Uninstall()
	{
		Try!(UninstallSystemdService());
		return .Ok;
	}

	public override int32 Start(bool debug)
	{
		return Run() case .Ok ? 0 : 1;
	}

	
	protected override Result<void> Run()
	{
		if (!Linux.IsSystemdAvailable)
		{
			Log.Error("systemd not available");
			return .Err;
		}

		if (Linux.SdBusOpenSystem(&_systemDbus) < 0) 
		{
			Log.Error(scope $"DBus failed to open system");
			return .Err;
		}

		if (_systemDbus == null) 
		{
			Log.Error(scope $"DBus System connection is NULL");
			return .Err;
		}

		let inhibitLockFD = {

			Linux.DBusErr error = default;
			Linux.DBusMsg* reply = default;
			if (Linux.SdBusCallMethod(_systemDbus,
				"org.freedesktop.login1",           // Service
			    "/org/freedesktop/login1",          // Object path
			    "org.freedesktop.login1.Manager",   // Interface
			    "Inhibit",                          // Method
				&error,
				&reply,
				"ssss",
				"shutdown".CStr(),
				Compiler.ProjectName.CStr(),
				"Cleanup".CStr(),
				"delay".CStr()
				) < 0)
			{
				Log.Error("Failed to acquire inhibit lock");
				return .Err;
			}
			defer Linux.SdBusMessageUnref(reply);

			int32 fd = ?;
			if (Linux.SdBusMessageReadBasic(reply, .UnixFD, &fd) < 0)
			{
				Log.Error("Failed to read fd for inhibit lock");
				return .Err;
			}

			fcntl(fd, F_DUPFD_CLOEXEC, 3)
		};
		defer close(inhibitLockFD);

		if (Linux.SdBusMatchSignal(_systemDbus, 
			&_shutdownSlot, 
			"org.freedesktop.login1", 
			"/org/freedesktop/login1", 
			"org.freedesktop.login1.Manager", 
			"PrepareForShutdown", (m, userdata, err) => {
				int32 start = ?;
				if (Linux.SdBusMessageReadBasic(m, .Bool, &start) < 0)
				{
					Log.Error("Failed to read 'PrepareForShutdown' start value");
					return 0;
				}
				let _this = (Self)Internal.UnsafeCastToObject(userdata);
				_this.OnShutdown(start != 0);
				return 0;
			}, Internal.UnsafeCastToPtr(this)) < 0) 
			{
				Log.Error("Failed to add signal handler for PrepareForShutdown");
			}

		if (Linux.SdBusMatchSignal(
			_systemDbus,
            null,                               // Slot (optional)
            LOGIND_SERVICE,          			// Sender
            SEAT_PATH,          				// Path (Manager object)
            "org.freedesktop.DBus.Properties",
            "PropertiesChanged",
			(m, userdata, ret_error) => {
				let _this = (Self)Internal.UnsafeCastToObject(userdata);
				_this.QueryUserState();
				return 0;
			},
			Internal.UnsafeCastToPtr(this)) < 0)
		{
			Log.Error("Failed to add signal handler for Session change");
		}

		return base.Run();
	}

	protected override void QueryUserState()
	{
		Linux.DBusErr error = default;
		defer Linux.SdBusErrorFree(&error);

		Linux.DBusMsg* responseMsg = ?;
		var r = SdBusGetProperty(_systemDbus, LOGIND_SERVICE, SEAT_PATH, "org.freedesktop.login1.Seat", "ActiveSession", &error, &responseMsg, "(so)");
		if (r < 0)
		{
			Log.Error(scope $"DBus Failed to query ActiveSession");
			return;
		}
		defer Linux.SdBusMessageUnref(responseMsg);

		char8* sessionId = ?;
		char8* sessionPath = ?;
		r = Linux.SdBusMessageRead(responseMsg, "(so)", &sessionId, &sessionPath);
		if (r < 0)
		{
			Log.Error(scope $"DBus Failed to parse ActiveSession");
			return;
		}

		if ((sessionPath == null) || (sessionPath[0] == '/' && sessionPath[1] == '\0'))
		{
			SendEvent(.Logout);
			return;
		}

		char8* name = ?;
		r = SdBusGetPropertyString(_systemDbus, LOGIND_SERVICE, sessionPath, SESSION_IFACE, "Name", &error, &name);
		if (r < 0)
		{
			Log.Error(scope $"DBus Failed to query Session name");
			return;
		}
		defer Internal.StdFree(name);

		char8* klass = ?;
		r = SdBusGetPropertyString(_systemDbus, LOGIND_SERVICE, sessionPath, SESSION_IFACE, "Class", &error, &klass);
		if (r < 0)
		{
			Log.Error(scope $"DBus Failed to query Session class");
			return;
		}
		defer Internal.StdFree(klass);

		let klassView = StringView(klass);

		if (klassView.Equals("user", true))
		{
			let nameView = StringView(name);
			SendEvent(.Login(nameView));
		}
		else if (klassView.Equals("greeter", true))
		{
			SendEvent(.Logout);
		}
		else
		{
			Log.Warning(scope $"Unknown session class '{klassView}'");
		}
	}

	protected override void QueryMonitorState()
	{
		SendEvent(.MonitorPower(true));
	}

	public override void Update(double deltaTime)
	{
		int32 r;
		while ((r = Linux.SdBusProcess(_systemDbus, null)) > 0) 
		{ }
		
		if (r < 0)
			Log.Error(scope $"DBus system process failed ({r})");

		Linux.SdBusWait(_systemDbus, 1000);
	}

	void OnShutdown(bool start)
	{
		Log.Trace(scope $"OnShutdown {start}");
		SendEvent(.Shutdown);
	}

}

#endif