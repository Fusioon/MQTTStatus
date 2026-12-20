using System;

using MQTTCommon;
using System.Threading;

namespace MQTTCompanion;

abstract class PlatformOS
{
	volatile bool _running;
	int _exitCode;

	public abstract Result<bool, bool> HandleArg(StringView current, ref Span<String> args);

	public abstract Result<void> Install();
	public abstract Result<void> Uninstall();

	public abstract Result<void> Init();

	public abstract void Update();

	public virtual IpcClientBase IPCManager => null;

	public int Run()
	{
		_running = true;
		while (_running)
		{
			Update();

			let ipcManager = IPCManager;
			if (ipcManager == null)
			{
				Thread.Sleep(500);
				continue;
			}

			ipcManager.ReadWait(.FromMilliseconds(500)).IgnoreError();
			String msg;
			while((msg = ipcManager.PopMessage()) != null)
			{
				defer delete msg;
				if (eClientCommand.TryParseFromMessage(msg) not case .Ok(let cmd))
				{
					Log.Warning(scope $"Unhandled IPC message:\n------\n{msg}\n------");
					continue;
				}
				
				HandleClientCommand(cmd).IgnoreError();
			}
		}

		return _exitCode;
	}

	public void Shutdown(int exitCode = 0)
	{
		_running = false;
		_exitCode = exitCode;
	}

	// Commands

	public virtual Result<void> SendServerCommand(eServerCommand cmd)
	{
		if (let ipc = IPCManager)
			return ipc.Send(cmd);

		return .Err;
	}

	public virtual Result<void> HandleClientCommand(eClientCommand cmd)
	{
		switch (cmd)
		{
			case .MonitorPowersave:
				return MonitorPowerSave();
			case .LockWorkstation:
				return LockWorkstation();
			case .MediaStop:
				return MediaControl(.Pause);
			case .MediaNext:
				return MediaControl(.Next);
			case .MediaPrev:
				return MediaControl(.Prev);
			case .AudioMute:
				return ToggleAudioMute();
			case .AudioSetVolume(let volume):
				return SetAudioVolume(volume);
			case .Notification(let title, let text):
				return SendNotification(title, text);
			case .QuitCompanion:
			{
				Shutdown();
				return .Ok;
			}
		}
	}


	public abstract Result<void> MonitorPowerSave();

	public abstract Result<void> LockWorkstation();

	public abstract Result<void> ToggleAudioMute();

	public enum eMediaControl
	{
		Pause,
		Next,
		Prev
	}

	public abstract Result<void> MediaControl(eMediaControl control);

	public abstract Result<void> SendNotification(StringView title, StringView text);

	public abstract Result<void> SetAudioVolume(uint32 value);
}