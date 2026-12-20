#if BF_PLATFORM_LINUX

using System;
using System.Collections;
using System.Diagnostics;
using System.IO;
using System.Interop;

using MQTTCommon;

namespace MQTTCompanion;

/// Turns the RGB backlight of a Keychron K4 HE off and back on through the
/// keyboard's VIA raw HID interface (/dev/hidrawN, usage page 0xFF60).
///
/// The backlight is switched off by setting the RGB Matrix brightness to 0 and
/// switched on by restoring the brightness it had before. VIA's "save" command
/// is never sent, so nothing is written to the keyboard's EEPROM: unplugging
/// the keyboard always brings back the user's own settings.
///
/// The device is opened for each operation and closed again, so unplugging,
/// replugging or switching connection mode needs no special handling. If the
/// keyboard is not connected, every call is a silent no-op.
///
/// The hidraw node must be readable and writable by the user, e.g. with a udev rule:
///   KERNEL=="hidraw*", ATTRS{idVendor}=="3434", ATTRS{idProduct}=="0e40", MODE="0660", TAG+="uaccess"
class KeychronK4HE
{
	const uint32 VENDOR_KEYCHRON = 0x3434;
	const uint32 PRODUCT_K4_HE = 0x0E40;         // wired (USB)
	const uint32 PRODUCT_KEYCHRON_LINK = 0xD030; // Keychron Link 2.4 GHz receiver

	// VIA protocol (QMK quantum/via.h)
	const uint8 VIA_GET_PROTOCOL_VERSION = 0x01;
	const uint8 VIA_CUSTOM_SET_VALUE = 0x07;
	const uint8 VIA_CUSTOM_GET_VALUE = 0x08;
	const uint8 VIA_UNHANDLED = 0xFF;
	const uint8 VIA_CHANNEL_RGB_MATRIX = 3;
	const uint8 VIA_RGB_MATRIX_BRIGHTNESS = 1;

	const int REPORT_SIZE = 32;
	const int32 REPLY_TIMEOUT_MS = 500;
	const int MAX_HIDRAW_DEVICES = 256;

	// Start of the raw HID report descriptor: Usage Page (0xFF60), Usage (0x61)
	static uint8[?] VIA_DESCRIPTOR_PREFIX = .(0x06, 0x60, 0xFF, 0x09, 0x61);

	const int32 O_RDWR = 0x2;
	const int32 O_CLOEXEC = 0x80000;
	const int16 POLLIN = 0x1;

	[CRepr]
	struct PollFd
	{
		public int32 fd;
		public int16 events;
		public int16 revents;
	}

	[CLink] static extern int32 open(char8* path, int32 flags);
	[CLink] static extern int read(int32 fd, void* buf, uint count);
	[CLink] static extern int write(int32 fd, void* buf, uint count);
	[CLink] static extern int32 close(int32 fd);
	[CLink] static extern int32 poll(PollFd* fds, uint nfds, int32 timeoutMs);

	/// Brightness to restore when the backlight is switched back on.
	uint8 _savedBrightness;
	/// True while the backlight is off because of us.
	bool _turnedOff;

	public void SetBacklight(bool on)
	{
		let fd = OpenDevice();
		if (fd < 0)
			return;
		defer close(fd);

		if (on)
			TurnOn(fd);
		else
			TurnOff(fd);
	}

	/// Restores the backlight if we switched it off. Call before exiting.
	public void Restore()
	{
		if (_turnedOff)
			SetBacklight(true);
	}

	void TurnOff(int32 fd)
	{
		uint8 current;
		switch (GetBrightness(fd))
		{
		case .Ok(let val): current = val;
		case .Err:
			Log.Warning("Keychron K4 HE: failed to read backlight brightness");
			return;
		}

		// Already dark, e.g. the user switched it off: leave it alone on wake-up too.
		if (current == 0)
			return;

		if (SetBrightness(fd, 0) case .Err)
		{
			Log.Warning("Keychron K4 HE: failed to switch backlight off");
			return;
		}

		_savedBrightness = current;
		_turnedOff = true;
		Log.Info(scope $"Keychron K4 HE: backlight off (saved brightness {current})");
	}

	void TurnOn(int32 fd)
	{
		if (!_turnedOff)
			return;

		_turnedOff = false;

		// If the user turned the backlight on while the monitors were off, keep their choice.
		if (GetBrightness(fd) case .Ok(let current) && current != 0)
			return;

		if (RestoreBrightness(fd, _savedBrightness) case .Err)
		{
			Log.Warning("Keychron K4 HE: failed to restore backlight");
			_turnedOff = true; // try again on the next "on" event
			return;
		}

		Log.Info(scope $"Keychron K4 HE: backlight on (brightness {_savedBrightness})");
	}

	/// The firmware rescales brightness internally, so writing back the value it
	/// reported reads back one lower (203 -> 202). Without correction, every
	/// off/on cycle would dim the keyboard. Nudge the written value up until it
	/// reads back as the original.
	static Result<void> RestoreBrightness(int32 fd, uint8 target)
	{
		let maxValue = Math.Min((int)target + 3, 255);
		for (int value = target; value <= maxValue; value++)
		{
			Try!(SetBrightness(fd, (uint8)value));
			if (Try!(GetBrightness(fd)) >= target)
				return .Ok;
		}

		return .Ok; // Off by one at worst, still better than staying dark.
	}

	static Result<uint8> GetBrightness(int32 fd)
	{
		uint8[?] request = .(VIA_CUSTOM_GET_VALUE, VIA_CHANNEL_RGB_MATRIX, VIA_RGB_MATRIX_BRIGHTNESS);
		uint8[REPORT_SIZE] reply = ?;
		Try!(Transact(fd, .(&request[0], request.Count), ref reply));
		return reply[3];
	}

	static Result<void> SetBrightness(int32 fd, uint8 value)
	{
		uint8[?] request = .(VIA_CUSTOM_SET_VALUE, VIA_CHANNEL_RGB_MATRIX, VIA_RGB_MATRIX_BRIGHTNESS, value);
		uint8[REPORT_SIZE] reply = ?;
		Try!(Transact(fd, .(&request[0], request.Count), ref reply));
		return .Ok;
	}

	/// Sends one VIA command and waits for its reply. VIA replies echo the
	/// request header (command, and for custom values channel and value id);
	/// anything else that arrives in between is skipped.
	static Result<void> Transact(int32 fd, Span<uint8> request, ref uint8[REPORT_SIZE] reply)
	{
		Debug.Assert(request.Length > 0 && request.Length <= REPORT_SIZE);

		// hidraw: the first byte is the report ID, 0 because the device does not use numbered reports.
		uint8[REPORT_SIZE + 1] packet = default;
		request.CopyTo(Span<uint8>(&packet[1], REPORT_SIZE));

		if (write(fd, &packet, (.)packet.Count) != packet.Count)
			return .Err;

		let headerLength = (request[0] == VIA_CUSTOM_GET_VALUE || request[0] == VIA_CUSTOM_SET_VALUE) ? 3 : 1;

		Stopwatch sw = scope .(true);
		while (true)
		{
			let remaining = REPLY_TIMEOUT_MS - (int32)sw.ElapsedMilliseconds;
			if (remaining <= 0)
				return .Err;

			PollFd pfd = .() { fd = fd, events = POLLIN };
			if (poll(&pfd, 1, remaining) <= 0)
				return .Err;

			let bytesRead = read(fd, &reply, (.)reply.Count);
			if (bytesRead < headerLength)
				return .Err;

			if (reply[0] == VIA_UNHANDLED)
				return .Err;

			if (StartsWith(.(&reply[0], headerLength), request.Slice(0, headerLength)))
				return .Ok;
		}
	}

	static bool StartsWith(Span<uint8> data, Span<uint8> prefix)
	{
		if (data.Length < prefix.Length)
			return false;

		for (int i < prefix.Length)
		{
			if (data[i] != prefix[i])
				return false;
		}
		return true;
	}

	/// Finds the VIA interface of a supported keyboard and opens it.
	/// Returns -1 if there is none.
	static int32 OpenDevice()
	{
		String path = scope .(64);
		String uevent = scope .(256);
		List<uint8> descriptor = scope .(64);

		for (int i < MAX_HIDRAW_DEVICES)
		{
			path..Clear().AppendF($"/sys/class/hidraw/hidraw{i}/device/uevent");
			uevent.Clear();
			if (File.ReadAllText(path, uevent) case .Err)
				continue;

			if (!IsSupportedDevice(uevent))
				continue;

			path..Clear().AppendF($"/sys/class/hidraw/hidraw{i}/device/report_descriptor");
			descriptor.Clear();
			if (File.ReadAll(path, descriptor) case .Err)
				continue;

			if (!StartsWith(descriptor, .(&VIA_DESCRIPTOR_PREFIX[0], VIA_DESCRIPTOR_PREFIX.Count)))
				continue;

			path..Clear().AppendF($"/dev/hidraw{i}");
			let fd = open(path, O_RDWR | O_CLOEXEC);
			if (fd < 0)
			{
				Log.Warning(scope $"Keychron K4 HE: cannot open '{path}', check the udev rule / permissions");
				continue;
			}

			uint8[?] request = .(VIA_GET_PROTOCOL_VERSION);
			uint8[REPORT_SIZE] reply = ?;
			if (Transact(fd, .(&request[0], request.Count), ref reply) case .Err)
			{
				Log.Warning(scope $"Keychron K4 HE: no VIA reply on '{path}'");
				close(fd);
				continue;
			}

			return fd;
		}

		return -1;
	}

	/// Checks the HID_ID line of a hidraw uevent file: "HID_ID=<bus>:<vendor>:<product>" in hex.
	static bool IsSupportedDevice(StringView uevent)
	{
		for (let line in uevent.Split('\n'))
		{
			if (!line.StartsWith("HID_ID="))
				continue;

			// Fields: bus (USB, Bluetooth, ...), vendor, product
			uint32[3] ids = default;
			int count = 0;
			for (let field in line.Substring("HID_ID=".Length).Split(':'))
			{
				if (count == ids.Count)
					return false;

				switch (uint32.Parse(field, .HexNumber))
				{
				case .Ok(let val): ids[count++] = val;
				case .Err: return false;
				}
			}

			if (count != ids.Count)
				return false;

			let (vendor, product) = (ids[1], ids[2]);
			return (vendor == VENDOR_KEYCHRON) && (product == PRODUCT_K4_HE || product == PRODUCT_KEYCHRON_LINK);
		}

		return false;
	}
}

#endif // BF_PLATFORM_LINUX
