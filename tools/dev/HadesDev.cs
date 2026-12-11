// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// Dev-only helper for in-run tests on one PC (loaded by tools\dev\hd.ps1 with
// Add-Type). Never used by the mod itself.
//   * Capture: DPI-aware copy of the Hades window's client area (scaled JPG/PNG).
//   * Input: SendInput keyboard/mouse events, each one sent ONLY if the Hades
//     process (by pid) owns the foreground window at that moment. If it does
//     not, the sequence stops (all keys/buttons we pressed are released first,
//     again only if Hades is still in front).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

public static class HadesDev
{
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr hWnd, out RECT r);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr hWnd, ref POINT p);
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
    [DllImport("user32.dll")] static extern uint SendInput(uint n, INPUT[] inputs, int size);
    [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint mapType);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, System.Text.StringBuilder sb, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, System.Text.StringBuilder sb, int n);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    delegate bool EnumProc(IntPtr h, IntPtr l);

    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Explicit)] struct UNION { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
    [StructLayout(LayoutKind.Sequential)] struct INPUT { public uint type; public UNION u; }

    const uint MOUSEEVENTF_MOVE = 1, LEFTDOWN = 2, LEFTUP = 4, RIGHTDOWN = 8, RIGHTUP = 16, ABSOLUTE = 0x8000, VIRTUALDESK = 0x4000;
    const uint KEYEVENTF_KEYUP = 2, KEYEVENTF_SCANCODE = 8;

    static bool dpiSet;
    public static void EnsureDpiAware()
    {
        if (dpiSet) return;
        dpiSet = true;
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch { try { SetProcessDPIAware(); } catch { } } // PER_MONITOR_AWARE_V2
    }

    public static string Log = "";
    static void L(string s) { Log += DateTime.Now.ToString("HH:mm:ss.fff") + " " + s + "\n"; }

    // Largest visible top-level window of the process.
    public static IntPtr FindWindow(int pid)
    {
        EnsureDpiAware();
        IntPtr best = IntPtr.Zero; long bestArea = -1;
        EnumWindows((h, l) => {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p == (uint)pid && IsWindowVisible(h)) {
                RECT r; GetWindowRect(h, out r);
                long a = (long)(r.R - r.L) * (r.B - r.T);
                if (a > bestArea) { bestArea = a; best = h; }
            }
            return true;
        }, IntPtr.Zero);
        return best;
    }

    public static string ListWindows(int pid)
    {
        EnsureDpiAware();
        var sb = new System.Text.StringBuilder();
        EnumWindows((h, l) => {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p == (uint)pid && IsWindowVisible(h)) {
                RECT r; GetWindowRect(h, out r);
                var t = new System.Text.StringBuilder(256); GetWindowText(h, t, 256);
                var c = new System.Text.StringBuilder(256); GetClassName(h, c, 256);
                sb.AppendFormat("{0} '{1}' class={2} rect=({3},{4})-({5},{6})\n", h, t, c, r.L, r.T, r.R, r.B);
            }
            return true;
        }, IntPtr.Zero);
        return sb.ToString();
    }

    public static string Foreground()
    {
        EnsureDpiAware();
        IntPtr h = GetForegroundWindow(); uint p; GetWindowThreadProcessId(h, out p);
        var t = new System.Text.StringBuilder(256); GetWindowText(h, t, 256);
        string name = "?"; try { name = Process.GetProcessById((int)p).ProcessName; } catch { }
        return string.Format("hwnd={0} pid={1} ({2}) title='{3}'", h, p, name, t);
    }

    // Window calls only (no keyboard/mouse input): bring the Hades window to the
    // front, or send it to the background (minimize). Used by in-run tests of
    // the background behaviour (DESIGN.md 6.1 decision 11 rule 3).
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();

    public static string Focus(int pid)
    {
        IntPtr w = FindWindow(pid);
        if (w == IntPtr.Zero) return "no Hades window";
        if (IsIconic(w)) ShowWindow(w, 9); // SW_RESTORE
        uint fgPid; uint fgThread = GetWindowThreadProcessId(GetForegroundWindow(), out fgPid);
        uint me = GetCurrentThreadId();
        bool attached = fgThread != 0 && fgThread != me && AttachThreadInput(me, fgThread, true);
        BringWindowToTop(w);
        bool ok = SetForegroundWindow(w);
        if (attached) AttachThreadInput(me, fgThread, false);
        Thread.Sleep(300);
        return "focus: SetForegroundWindow=" + ok + "; foreground now " + Foreground();
    }

    public static string Minimize(int pid)
    {
        IntPtr w = FindWindow(pid);
        if (w == IntPtr.Zero) return "no Hades window";
        ShowWindow(w, 6); // SW_MINIMIZE
        Thread.Sleep(300);
        return "minimized; foreground now " + Foreground();
    }

    public static bool IsHadesForeground(int pid)
    {
        IntPtr h = GetForegroundWindow(); uint p; GetWindowThreadProcessId(h, out p);
        return p == (uint)pid;
    }

    static RECT ClientScreenRect(IntPtr w)
    {
        RECT r; GetClientRect(w, out r);
        POINT o = new POINT(); ClientToScreen(w, ref o);
        return new RECT { L = o.X, T = o.Y, R = o.X + r.R, B = o.Y + r.B };
    }

    public static string Capture(int pid, string path, double scale, bool fullScreen)
    {
        EnsureDpiAware();
        RECT r;
        if (fullScreen) {
            r = new RECT { L = GetSystemMetrics(76), T = GetSystemMetrics(77) };
            r.R = r.L + GetSystemMetrics(78); r.B = r.T + GetSystemMetrics(79);
        } else {
            IntPtr w = FindWindow(pid);
            if (w == IntPtr.Zero) return "no window for pid " + pid;
            r = ClientScreenRect(w);
        }
        int wd = r.R - r.L, ht = r.B - r.T;
        if (wd <= 0 || ht <= 0) return "empty rect";
        using (var bmp = new Bitmap(wd, ht, PixelFormat.Format24bppRgb)) {
            using (var g = Graphics.FromImage(bmp)) g.CopyFromScreen(r.L, r.T, 0, 0, new Size(wd, ht));
            int sw = Math.Max(1, (int)(wd * scale)), sh = Math.Max(1, (int)(ht * scale));
            using (var small = new Bitmap(sw, sh)) {
                using (var g2 = Graphics.FromImage(small)) {
                    g2.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
                    g2.DrawImage(bmp, 0, 0, sw, sh);
                }
                if (path.EndsWith(".png", StringComparison.OrdinalIgnoreCase)) small.Save(path, ImageFormat.Png);
                else {
                    var enc = Array.Find(ImageCodecInfo.GetImageEncoders(), e => e.MimeType == "image/jpeg");
                    var ps = new EncoderParameters(1); ps.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 80L);
                    small.Save(path, enc, ps);
                }
            }
        }
        return string.Format("captured ({0},{1})-({2},{3}) {4}x{5} -> {6}", r.L, r.T, r.R, r.B, wd, ht, path);
    }

    // ------------------------------------------------------------ input
    static readonly HashSet<string> held = new HashSet<string>();

    static ushort Vk(string key)
    {
        switch (key.ToUpperInvariant()) {
            case "SPACE": return 0x20; case "ENTER": return 0x0D; case "ESC": return 0x1B; case "TAB": return 0x09;
            case "SHIFT": return 0x10; case "CTRL": return 0x11; case "ALT": return 0x12;
            case "LEFT": return 0x25; case "UP": return 0x26; case "RIGHT": return 0x27; case "DOWN": return 0x28;
        }
        if (key.Length == 1) return (ushort)char.ToUpperInvariant(key[0]);
        throw new ArgumentException("unknown key " + key);
    }

    static bool Send(int pid, INPUT inp, string what)
    {
        if (!IsHadesForeground(pid)) { L("ABORT before " + what + ": foreground is " + Foreground()); return false; }
        var arr = new[] { inp };
        uint n = SendInput(1, arr, Marshal.SizeOf(typeof(INPUT)));
        if (n != 1) { L("SendInput failed for " + what + " err=" + Marshal.GetLastWin32Error()); return false; }
        return true;
    }

    static INPUT KeyInput(string key, bool up)
    {
        ushort vk = Vk(key);
        ushort sc = (ushort)MapVirtualKey(vk, 0);
        bool ext = vk >= 0x25 && vk <= 0x28;
        var i = new INPUT { type = 1 };
        i.u.ki = new KEYBDINPUT { wVk = vk, wScan = sc, dwFlags = (up ? KEYEVENTF_KEYUP : 0u) | (ext ? 1u : 0u) };
        return i;
    }

    public static bool KeyDown(int pid, string key) { if (!Send(pid, KeyInput(key, false), "down " + key)) return false; held.Add("K:" + key); return true; }
    public static bool KeyUp(int pid, string key) { held.Remove("K:" + key); return Send(pid, KeyInput(key, true), "up " + key); }

    // Moves the cursor to (fx, fy) = fractions of the Hades client area.
    public static bool MoveTo(int pid, double fx, double fy)
    {
        EnsureDpiAware();
        IntPtr w = FindWindow(pid);
        if (w == IntPtr.Zero) { L("no window"); return false; }
        RECT r = ClientScreenRect(w);
        int x = r.L + (int)Math.Round((r.R - r.L) * fx), y = r.T + (int)Math.Round((r.B - r.T) * fy);
        int vx = GetSystemMetrics(76), vy = GetSystemMetrics(77), vw = GetSystemMetrics(78), vh = GetSystemMetrics(79);
        var i = new INPUT { type = 0 };
        i.u.mi = new MOUSEINPUT {
            dx = (int)Math.Round((x - vx) * 65535.0 / (vw - 1)), dy = (int)Math.Round((y - vy) * 65535.0 / (vh - 1)),
            dwFlags = MOUSEEVENTF_MOVE | ABSOLUTE | VIRTUALDESK };
        return Send(pid, i, string.Format("move {0:F3},{1:F3} -> {2},{3}", fx, fy, x, y));
    }

    static bool Button(int pid, bool right, bool up)
    {
        var i = new INPUT { type = 0 };
        i.u.mi = new MOUSEINPUT { dwFlags = right ? (up ? RIGHTUP : RIGHTDOWN) : (up ? LEFTUP : LEFTDOWN) };
        string tag = right ? "M:R" : "M:L";
        if (up) held.Remove(tag);
        bool ok = Send(pid, i, (right ? "right " : "left ") + (up ? "up" : "down"));
        if (ok && !up) held.Add(tag);
        return ok;
    }
    public static bool MouseDown(int pid, bool right) { return Button(pid, right, false); }
    public static bool MouseUp(int pid, bool right) { return Button(pid, right, true); }

    public static void ReleaseAll(int pid)
    {
        foreach (var h in new List<string>(held)) {
            if (h.StartsWith("K:")) KeyUp(pid, h.Substring(2));
            else Button(pid, h == "M:R", true);
        }
    }

    // Script: one command per line
    //   wait <ms> | down <key> | up <key> | tap <key> [ms] | hold <key> <ms>
    //   move <fx> <fy> | click [<fx> <fy>] | rclick [<fx> <fy>] | ldown | lup | rdown | rup
    //   shot <path> [scale] | mark <text>       (mark only goes to the returned log)
    public static string RunScript(int pid, string[] lines)
    {
        Log = "";
        var sw = Stopwatch.StartNew();
        bool ok = true;
        foreach (var raw in lines) {
            var line = raw.Trim();
            if (line.Length == 0 || line.StartsWith("#")) continue;
            var a = line.Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
            var c = a[0].ToLowerInvariant();
            Func<int, double> D = k => double.Parse(a[k], System.Globalization.CultureInfo.InvariantCulture);
            switch (c) {
                case "wait": Thread.Sleep((int)D(1)); break;
                case "down": ok = KeyDown(pid, a[1]); break;
                case "up": ok = KeyUp(pid, a[1]); break;
                case "tap": ok = KeyDown(pid, a[1]); if (ok) { Thread.Sleep(a.Length > 2 ? (int)D(2) : 60); ok = KeyUp(pid, a[1]); } break;
                case "hold": ok = KeyDown(pid, a[1]); if (ok) { Thread.Sleep((int)D(2)); ok = KeyUp(pid, a[1]); } break;
                case "move": ok = MoveTo(pid, D(1), D(2)); break;
                case "click":
                case "rclick":
                    if (a.Length >= 3) ok = MoveTo(pid, D(1), D(2));
                    if (ok) { Thread.Sleep(80); ok = Button(pid, c == "rclick", false); }
                    if (ok) { Thread.Sleep(70); ok = Button(pid, c == "rclick", true); }
                    break;
                case "ldown": ok = Button(pid, false, false); break;
                case "lup": ok = Button(pid, false, true); break;
                case "rdown": ok = Button(pid, true, false); break;
                case "rup": ok = Button(pid, true, true); break;
                case "shot": L(Capture(pid, a[1], a.Length > 2 ? D(2) : 0.25, false)); break;
                case "mark": L("MARK " + line.Substring(5)); break;
                default: L("unknown command: " + line); ok = false; break;
            }
            if (c != "shot" && c != "mark" && c != "wait") L(string.Format("t={0} {1} -> {2}", sw.ElapsedMilliseconds, line, ok ? "ok" : "STOPPED"));
            if (!ok) break;
        }
        if (IsHadesForeground(pid)) ReleaseAll(pid); else if (held.Count > 0) L("NOT releasing " + string.Join(",", held) + ": Hades not in front");
        L(ok ? "script done" : "script STOPPED");
        return Log;
    }
}
