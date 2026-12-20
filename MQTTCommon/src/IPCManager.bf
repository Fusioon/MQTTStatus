using System;
using System.Interop;
using System.Collections;

#if BF_PLATFORM_WINDOWS
using MQTTCommon.Win32;
#endif

namespace MQTTCommon;

class MessageHandler
{
	append String _buffer;
	append List<String> _messages ~ ClearAndDeleteItems!(_);

	[NoDiscard]
	public String PopMessage()
	{
		if (_messages.IsEmpty)
			return null;

		return _messages.PopFront();
	}

	public void ClearBuffer()
	{
		_buffer.Clear();
	}

	protected Result<void, bool> ReadData(Span<uint8> data)
	{
		switch (System.Text.Encoding.UTF8.DecodeToUTF8(data, _buffer))
		{
		case .Ok:
		case .Err(let err):
			{
				if (err case .FormatError)
					return .Err(false);
			}
		}

		return .Ok;
	}

	protected Result<void> ParseDataAndClearBuffer()
	{
		int lastEnd = 0;
		int prevIndex = 0;
		while (prevIndex < _buffer.Length)
		{
			int crPos = _buffer.IndexOf('\n', prevIndex);
			if (crPos > 0)
			{
				if (_buffer[crPos - 1] != '\\')
				{
					String msg = new String(_buffer, lastEnd, crPos - lastEnd);
					_messages.Add(msg);
					lastEnd = crPos + 1;
				}
			}
			else 
			{
				if (lastEnd < _buffer.Length)
				{
					String msg = new String(_buffer, lastEnd);
					_messages.Add(msg);
				}
				break;
			}

			prevIndex = crPos + 1;
		}

		_buffer.Clear();
		return .Ok;
	}
}

abstract class IpcServerBase : MessageHandler
{
	public abstract Result<void> Init();
	public abstract Result<void> Send(StringView msg);
	public abstract Result<void> ReadWait(TimeSpan timeout);
	//public abstract Result<void> Update();

	public virtual Result<void> Send(eClientCommand cmd)
	{
		let buffer = eClientCommand.ToMessage(cmd, .. scope .());
		return Send(buffer);
	}

}

abstract class IpcClientBase : MessageHandler
{
	public abstract Result<void> Send(StringView msg);
	public abstract Result<void> ReadWait(TimeSpan timeout);
	//public abstract Result<bool> Update(bool peekFirst = true);

	public virtual Result<void> Send(eServerCommand cmd)
	{
		let buffer = eServerCommand.ToMessage(cmd, .. scope .());
		return Send(buffer);
	}

}


#if BF_PLATFORM_WINDOWS

class Win32_IPCServer: IpcServerBase
{

	const int32 BUFFER_SIZE = 1024;
	const String NAME = "FU_MQTTStatus";

	bool _pipeConnected;
	Windows.Handle _pipeHandle ~ _.Close();

	public static readonly String s_pipeName = String.ConstF(@$"\\.\pipe\{NAME}");

	public override Result<void> Init()
	{
		SECURITY_ATTRIBUTES sa = .(){
			nLength = sizeof(SECURITY_ATTRIBUTES),
			bInheritHandle = true
		};
		SECURITY_DESCRIPTOR sd;

		InitializeSecurityDescriptor(&sd, SECURITY_DESCRIPTOR_REVISION);
		SetSecurityDescriptorDacl(&sd, true, null, false); // Grants access to everyone
		sa.lpSecurityDescriptor = &sd;

		_pipeHandle = Windows.CreateNamedPipeA(s_pipeName,
			Windows.PIPE_ACCESS_DUPLEX,       // read/write access 
			Windows.PIPE_TYPE_MESSAGE |       // message type pipe 
			Windows.PIPE_READMODE_MESSAGE |   // message-read mode 
			Windows.PIPE_NOWAIT,
			1, // max. instances  
			BUFFER_SIZE,              // output buffer size 
			BUFFER_SIZE,              // input buffer size 
			0 /*NMPWAIT_USE_DEFAULT_WAIT*/, // client time-out 
			(.)&sa);

		if (_pipeHandle.IsInvalid)
		{
			int32 lastError = Windows.GetLastError();
			Log.Error(scope $"[IPCServer] Failed to create read named pipe ({lastError})");
			return .Err;
		}

		return .Ok;
	}

	Result<void> Connect()
	{
		if (_pipeConnected)
			return .Ok;

		if (!Windows.ConnectNamedPipe(_pipeHandle, null))
		{
			int32 lastError = Windows.GetLastError();

			if ((lastError != Windows.ERROR_PIPE_CONNECTED) && (lastError != Windows.ERROR_NO_DATA))
				return .Err;
		}
		_pipeConnected = true;
		return .Ok;
	}

	public override Result<void> Send(StringView msg)
	{
		Try!(Connect());

		if (Windows.WriteFile(_pipeHandle, (uint8*)msg.Ptr, (int32)msg.Length, let written, null) == 0)
		{
			const int ERROR_BAD_PIPE = 0xE6;
			const int ERROR_NO_DATA = 0xE8;
			const int ERROR_PIPE_NOT_CONNECTED = 0xE9;

			let err = Windows.GetLastError();
			Log.Error(scope $"[IPCServer] Win32 WriteFile failed err: (0x{err:X})");

			switch(err)
			{
			case ERROR_BAD_PIPE:
			case ERROR_NO_DATA:
			case ERROR_PIPE_NOT_CONNECTED:
				_pipeConnected = false;
				return .Err;
			}

			return .Err;
		}

		return .Ok;
	}

	public override Result<void> Update()
	{
		Try!(Connect());

		uint8[1024] buffer = default;

		int32 bytesRead;
		int32 result = Windows.ReadFile(_pipeHandle, &buffer, buffer.Count, out bytesRead, null);
		if ((result <= 0) || (bytesRead == 0))
		{
			int32 lastError = Windows.GetLastError();
			if (lastError == Windows.ERROR_BROKEN_PIPE)
			{
				_pipeConnected = false;
				Windows.DisconnectNamedPipe(_pipeHandle);
			}

			return .Err;
		}

		Try!(ReadData(.(&buffer, bytesRead)));
		return .Ok;
	}
}

class Win32_IPCClient : IpcClientBase
{
	bool _pipeConnected;
	Windows.Handle _pipeHandle ~ _.Close();

	Result<void> Connect()
	{
		if (_pipeConnected)
			return .Ok;

		_pipeHandle = Windows.CreateFileA(Win32_IPCServer.s_pipeName, Windows.FILE_READ_DATA | Windows.FILE_WRITE_DATA, .None, null, .Open, Windows.FILE_FLAG_OVERLAPPED, .NullHandle);
		if (_pipeHandle.IsInvalid)
		{
			let err = Windows.GetLastError();
			if (err != Windows.ERROR_FILE_NOT_FOUND)
				Log.Error(scope $"[IPCClient] Win32 CreateFile '{Win32_IPCServer.s_pipeName}' failed ({err})");

			return .Err;
		}

		_pipeConnected = true;
		return .Ok;
	}

	public override Result<void> Send(StringView msg)
	{
		Try!(Connect());
		if (Windows.WriteFile(_pipeHandle, (uint8*)msg.Ptr, (int32)msg.Length, let written, null) == 0)
		{
			const int ERROR_BAD_PIPE = 0xE6;
			const int ERROR_NO_DATA = 0xE8;
			const int ERROR_PIPE_NOT_CONNECTED = 0xE9;

			let err = Windows.GetLastError();
			Log.Error(scope $"[IPCClient] Win32 WriteFile failed err: (0x{err:X})");

			switch(err)
			{
			case ERROR_NO_DATA:

			case ERROR_BAD_PIPE, ERROR_PIPE_NOT_CONNECTED:
				_pipeHandle.Close();
				_pipeHandle = default;
				_pipeConnected = false;
				return .Err;
			}

			return .Err;
		}

		return .Ok;
	}

	public override Result<bool> Update(bool peekFirst = true)
	{
		Try!(Connect());

		uint32 bytesAval = 0;
		if (peekFirst && PeekNamedPipe(_pipeHandle, null, 0, null , &bytesAval, null) && bytesAval == 0)
			return .Ok(false);

		uint8[1024] buffer = default;
		int32 bytesRead;

		int32 result = Windows.ReadFile(_pipeHandle, &buffer, buffer.Count, out bytesRead, null);
		if ((result <= 0) || (bytesRead == 0))
		{
			int32 lastError = Windows.GetLastError();
			if (lastError == Windows.ERROR_BROKEN_PIPE)
			{
				_pipeHandle.Close();
				_pipeHandle = default;
				_pipeConnected = false;
			}
			return .Err;
		}

		Try!(_msgHandler.ReadData(.(&buffer, bytesRead)));
		return .Ok(true);
	}
}

#elif BF_PLATFORM_LINUX

class UnixSocketIPC
{
	public const String SOCKET_NAME = "mqttstatus.sock";
	public const String DEBUG_SOCKET_PATH = $"/tmp/{SOCKET_NAME}";
	
	[CRepr]
	public struct sockaddr
	{
	    public uint16 sa_family;
	}

	// C-compatible struct representations
	[CRepr]
	public struct sockaddr_un : sockaddr
	{
	    public uint16 sun_family { get => sa_family; set mut => sa_family = value; }
	    // On Linux, the path limit for AF_UNIX is exactly 108 bytes
	    public char8[108] sun_path; 
	}

	

	// Architecture/OS specific constants (Standard for x86_64 Linux)
	public const int32 AF_UNIX = 1;
	public const int32 SOCK_STREAM = 1;
	public const int32 O_NONBLOCK = 2048;

	public const int32 SOCK_NONBLOCK = O_NONBLOCK;

	public const int32 F_GETFL = 3;
	public const int32 F_SETFL = 4;


	public const int32 EINTR = 4;
	public const int32 EAGAIN = 11;
	public const int32 EPIPE = 32;
	public const int32 ECONNRESET = 104;

	public const int32 MSG_NOSIGNAL = 0x4000;

	// --- Socket Lifecycle ---

	[CLink]
	public static extern int32 socket(int32 domain, int32 type, int32 protocol);

	[CLink]
	public static extern int32 bind(int32 sockfd, sockaddr* addr, uint32 addrlen);

	[CLink]
	public static extern int32 listen(int32 sockfd, int32 backlog);

	[CLink]
	public static extern int32 accept(int32 sockfd, sockaddr* addr, uint32* addrlen);

	[CLink]
	public static extern int32 accept4(int32 sockfd, sockaddr* addr, uint32* addrlen, int32 flags);

	[CLink]
	public static extern int32 connect(int32 sockfd, sockaddr* addr, uint32 addrlen);

	// --- I/O Operations ---

	// Note: ssize_t on 64-bit Linux is a 64-bit signed integer (int).
	// size_t is a 64-bit unsigned integer (uint).

	[CLink]
	public static extern int read(int32 fd, void* buf, uint count);

	[CLink]
	public static extern int write(int32 fd, void* buf, uint count);

	[CLink]
	public static extern int send(int32 sockfd, void* buf, uint size, int32 flags);

	// --- Cleanup Operations ---

	[CLink]
	public static extern int32 unlink(char8* pathname);

	[CLink]
	public static extern int32 close(int32 fd);

	
	[CLink]
	public static extern int32 fcntl(int32 fd, int32 op, ...);

	[CLink]
	public static extern int32* __errno_location();

	public static int32 errno => *__errno_location();

}

using static MQTTCommon.UnixSocketIPC;

class epoll
{
	const int32 EPOLLIN = 0x1;

	const int32 EPOLL_CTL_ADD = 1;
	const int32 EPOLL_CTL_DEL = 2;
	const int32 EPOLL_CTL_MOD = 3;

	[CLink]
	static extern int32 epoll_create1(int32 flags);

	[CLink]
	static extern int32 epoll_ctl(int32 epfd, int32 op, int32 fd, epoll_event* event);

	[CLink]
	static extern int32 epoll_wait(int32 epfd, epoll_event* events, int32 n, int32 timeout);

	[CRepr]
	public struct epoll_event
	{
		public uint32 events;
		public using public epoll_data data;
	}

	[CRepr, Union]
	public struct epoll_data
	{
		public void* ptr;
		public int32 fd;
		public uint32 u32;
		public uint64 u64;
	}

	int32 _fd = -1 ~ close(_);

	bool IsValid => _fd >= 0;

	public Result<void> Init()
	{
		_fd = epoll_create1(0);
		if (_fd < 0)
			return .Err;

		return .Ok;
	}

	public Result<void> AddFD(int32 fd, epoll_data data)
	{
		epoll_event event = .{
			events = EPOLLIN,
			data = data
		};
		if (epoll_ctl(_fd, EPOLL_CTL_ADD, fd, &event) == -1)
		{
			return .Err;
		}
		return .Ok;
	}

	public Result<void> RemoveFD(int32 fd)
	{
		if (epoll_ctl(_fd, EPOLL_CTL_DEL, fd, null) == -1)
		{
			return .Err;
		}
		return .Ok;
	}

	public Result<int32> WaitFor(Span<epoll_event> events, TimeSpan timeout)
	{
		let timeoutMs = (int32)((timeout == TimeSpan.MaxValue) ? -1 :
				(timeout == TimeSpan.MinValue) ? 0 : timeout.TotalMilliseconds);

		let count = epoll_wait(_fd, events.Ptr, (.)events.Length, timeoutMs);
		if (count == -1)
			return .Err;

		return count;
	}
}

class UnixSocket_IpcServer: IpcServerBase
{
	int32 _serverFd = -1 ~ close(_);
	int32 _clientFd = -1 ~ close(_);

	append epoll _epoll;

	public override Result<void> Init()
	{
		_serverFd = socket(AF_UNIX, SOCK_STREAM, 0);
		if (_serverFd < 0)
		{
			Log.Error("Failed to create socket");
			return .Err;
		}
		let flags = fcntl(_serverFd, F_GETFL);
		if (fcntl(_serverFd, F_SETFL, flags | O_NONBLOCK) < 0)
		{
			Log.Error("Failed to set socket non-blocking");
			return .Err;
		}

		String socketPath = scope .();
		switch (Environment.GetEnvironmentVariable("RUNTIME_DIRECTORY", socketPath))
		{
		case .Ok:
			System.IO.Path.Combine(socketPath, UnixSocketIPC.SOCKET_NAME);
		case .Err:
			socketPath.Set(DEBUG_SOCKET_PATH);
		}

		sockaddr_un addr = ?;
		addr.sun_family = AF_UNIX;
		if (socketPath.Length >= addr.sun_path.Count - 1)
		{
			Log.Error(scope $"Socket path too long '{socketPath}'");
			return .Err;
		}
		
		StringView(socketPath).CopyTo(addr.sun_path);
		addr.sun_path[socketPath.Length] = 0;
		unlink(&addr.sun_path);

		if (bind(_serverFd, &addr, sizeof(sockaddr_un)) < 0)
		{
			Log.Error("Failed to bind socket");
			return .Err;
		}
		if (listen(_serverFd, 1) < 0)
		{
			Log.Error("Failed to listen on socket");
			return .Err;
		}

		if (_epoll.Init() case .Err)
		{
			Log.Error(scope $"Failed to init epoll {errno}");
			return .Err;
		}

		_epoll.AddFD(_serverFd, .(){ fd = _serverFd });

		return .Ok;
	}

	Result<void> Connect()
	{
		if (_clientFd >= 0)
			return .Ok;

		_clientFd = accept4(_serverFd, null, null, SOCK_NONBLOCK);
		if (_clientFd >= 0)
		{
			_epoll.AddFD(_clientFd, .(){ fd = _clientFd });
			return .Ok;
		}

		switch (errno)
		{
		case EAGAIN:
		default:
			{
				Log.Error(scope $"Failed to accept socket connection ({_})");
			}
		}
		return .Err;
	}

	public override Result<void> Send(StringView msg)
	{
		Try!(Connect());

		let result = send(_clientFd, msg.Ptr, (.)msg.Length, MSG_NOSIGNAL);
		if (result >= 0)
			return .Ok;

		switch (errno)
		{
		case EPIPE, ECONNRESET:
			DisconnectClient();
		}

		return .Err;
	}

	public override Result<void> ReadWait(TimeSpan timeout)
	{
		epoll.epoll_event[10] events = ?;
		let count = Try!(_epoll.WaitFor(events, timeout));
		if (count == 0)
			return .Ok;

		for (int32 i < count)
		{
			let e = events[i];
			if (e.data.fd == _serverFd)
			{
				Try!(Connect());
				continue;
			}
			else if (e.data.fd == _clientFd)
			{
				uint8[1024] buffer = ?;
				DATA_LOOP:
				for (int32 tries < 10)
				{
					let result = read(e.fd, &buffer, buffer.Count);
					if (result == 0)
					{
						DisconnectClient();
						return .Err;
					}
					else if (result < 0)
					{
						switch (errno)
						{
						case EAGAIN:
							break DATA_LOOP;

						case EINTR:
							continue DATA_LOOP;
						}

						DisconnectClient();
						return .Err;
					}

					Try!(ReadData(.(&buffer, result)));
				}
			}
			else
			{
				Log.Warning("Unknown file descriptor on event");
			}

		}

		Try!(ParseDataAndClearBuffer());
		return .Ok;
	}

	void DisconnectClient()
	{
		if (_clientFd == -1)
			return;

		_epoll.RemoveFD(_clientFd).IgnoreError();
		close(_clientFd);
		_clientFd = -1;
	}
}

class UnixSocket_IpcClient : IpcClientBase
{
	int32 _socketFd = -1 ~ close(_);
	bool _connected = false;
	bool _epollInit = false;

	append epoll _epoll;

	sockaddr_un _sockaddr;

	public Result<void> Init(StringView socketDirPath)
	{
		_sockaddr = ?;
		_sockaddr.sa_family = AF_UNIX;

		String path = scope .();
		if (socketDirPath.IsEmpty)
		{
			path.Set(DEBUG_SOCKET_PATH);
		}
		else
		{
			System.IO.Path.Combine(path, socketDirPath, SOCKET_NAME);
		}


		if (path.Length >= _sockaddr.sun_path.Count - 1)
		{
			Log.Error(scope $"Socket path too long '{path}'");
			return .Err;
		}

		StringView(path).CopyTo(_sockaddr.sun_path);
		_sockaddr.sun_path[path.Length] = 0;
		return .Ok;
	}

	Result<void> Connect()
	{
		if (_connected)
			return .Ok;

		if (_socketFd < 0)
		{
			_socketFd = socket(AF_UNIX, SOCK_STREAM, 0);

			let flags = fcntl(_socketFd, F_GETFL);
			if (fcntl(_socketFd, F_SETFL, flags | O_NONBLOCK) < 0)
			{
				Log.Error("Failed to set socket non-blocking");
				return .Err;
			}

			if (!_epollInit)
			{
				_epollInit = true;

				if (_epoll.Init() case .Err)
				{
					Log.Error(scope $"Failed to init epoll {errno}");
					return .Err;
				}
			}
			
		}

		if (connect(_socketFd, &_sockaddr, sizeof(sockaddr_un)) < 0)
		{
			_connected = false;
			switch (errno)
			{

			}
			return .Err;
		}

		_connected = true;
		_epoll.AddFD(_socketFd, .() { fd = _socketFd });
		return .Ok;
	}

	void Disconnect()
	{
		if (_connected)
		{
			_epoll.RemoveFD(_socketFd).IgnoreError();
			close(_socketFd);
			_socketFd = -1;
		}

		_connected = false;
	}

	public override Result<void> Send(StringView msg)
	{
		Try!(Connect());

		let result = send(_socketFd, msg.Ptr, (.)msg.Length, MSG_NOSIGNAL);
		if (result >= 0)
			return .Ok;

		switch (errno)
		{
		case EPIPE, ECONNRESET:
			Disconnect();
		}

		return .Err;
	}

	public override Result<void> ReadWait(TimeSpan timeout)
	{
		Try!(Connect());

		epoll.epoll_event[10] events = ?;
		let count = Try!(_epoll.WaitFor(events, timeout));
		if (count == 0)
		{
			return .Ok;
		}

		for (int32 i < count)
		{
			uint8[1024] buffer = ?;
			DATA_LOOP:
			for (int32 tries < 10)
			{
				let result = read(events[i].fd, &buffer, buffer.Count);
				if (result == 0)
				{
					Disconnect();
					return .Err;
				}
				else if (result < 0)
				{
					switch (errno)
					{
					case EAGAIN:
						break DATA_LOOP;

					case EINTR:
						continue DATA_LOOP;
					}

					return .Err;
				}

				Try!(ReadData(.(&buffer, result)));
			}
		}

		Try!(ParseDataAndClearBuffer());
		return .Ok;
	}
}

#endif

