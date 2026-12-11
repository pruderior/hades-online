// Offline PDB survey via system dbghelp.dll (read-only). Loaded by pdbsurvey.ps1 through Add-Type.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public class SymRec {
    public string Name; public ulong Rva; public uint Size; public uint Tag; public uint TypeIndex; public uint Index;
}

public static class PdbSurvey {
    const string DBG = @"C:\Windows\System32\dbghelp.dll";
    [DllImport(DBG, SetLastError = true, CharSet = CharSet.Unicode)] static extern bool SymInitializeW(IntPtr h, string path, bool invade);
    [DllImport(DBG, SetLastError = true)] static extern bool SymCleanup(IntPtr h);
    [DllImport(DBG, SetLastError = true)] static extern uint SymSetOptions(uint o);
    [DllImport(DBG, SetLastError = true, CharSet = CharSet.Unicode)] static extern ulong SymLoadModuleExW(IntPtr h, IntPtr file, string image, string module, ulong baseOfDll, uint dllSize, IntPtr data, uint flags);
    public delegate bool EnumCb(IntPtr pSymInfo, uint size, IntPtr ctx);
    [DllImport(DBG, SetLastError = true, CharSet = CharSet.Unicode)] static extern bool SymEnumSymbolsW(IntPtr h, ulong baseOfDll, string mask, EnumCb cb, IntPtr ctx);
    [DllImport(DBG, SetLastError = true, CharSet = CharSet.Unicode)] static extern bool SymEnumTypesByNameW(IntPtr h, ulong baseOfDll, string mask, EnumCb cb, IntPtr ctx);
    [DllImport(DBG, SetLastError = true)] static extern bool SymGetTypeInfo(IntPtr h, ulong modBase, uint typeId, int getType, IntPtr pInfo);
    [DllImport(DBG, SetLastError = true)] static extern bool SymGetModuleInfoW64(IntPtr h, ulong addr, IntPtr info);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr p);

    const int TI_GET_SYMTAG = 0, TI_GET_SYMNAME = 1, TI_GET_LENGTH = 2, TI_GET_TYPEID = 4, TI_GET_BASETYPE = 5,
              TI_FINDCHILDREN = 7, TI_GET_DATAKIND = 8, TI_GET_OFFSET = 10, TI_GET_COUNT = 12, TI_GET_CHILDRENCOUNT = 13,
              TI_GET_BITPOSITION = 14, TI_GET_CLASSPARENTID = 18;

    static IntPtr H = new IntPtr(0x5151);
    public static ulong Base;

    public static string Init(string dllPath, ulong fakeBase) {
        SymSetOptions(0x00000002 /*UNDNAME*/ | 0x00000200 /*FAIL_CRITICAL_ERRORS*/);
        if (!SymInitializeW(H, Path.GetDirectoryName(dllPath), false)) return "SymInitialize failed " + Marshal.GetLastWin32Error();
        Base = SymLoadModuleExW(H, IntPtr.Zero, dllPath, null, fakeBase, 0, IntPtr.Zero, 0);
        if (Base == 0) return "SymLoadModuleEx failed " + Marshal.GetLastWin32Error();
        // IMAGEHLP_MODULEW64: SymType at offset 0x24? read generously
        IntPtr mi = Marshal.AllocHGlobal(0x1000);
        for (int i = 0; i < 0x1000; i++) Marshal.WriteByte(mi, i, 0);
        Marshal.WriteInt32(mi, 0, 0xC88 + 0x10); // try sizes below
        string info = "";
        foreach (int sz in new int[] { 0xCB8, 0xC88, 0x690, 0x248 }) {
            Marshal.WriteInt32(mi, 0, sz);
            if (SymGetModuleInfoW64(H, Base, mi)) {
                int symType = Marshal.ReadInt32(mi, 0x24); // SYM_TYPE: 3=SymPdb
                string pdb = Marshal.PtrToStringUni(new IntPtr(mi.ToInt64() + 0x23C));
                info = "SymType=" + symType + " (3=SymPdb) LoadedPdb=" + pdb;
                break;
            }
        }
        Marshal.FreeHGlobal(mi);
        return "OK base=0x" + Base.ToString("X") + " " + info;
    }

    public static void Cleanup() { SymCleanup(H); }

    static SymRec Read(IntPtr p) {
        var r = new SymRec();
        r.TypeIndex = (uint)Marshal.ReadInt32(p, 4);
        r.Index = (uint)Marshal.ReadInt32(p, 24);
        r.Size = (uint)Marshal.ReadInt32(p, 28);
        ulong addr = (ulong)Marshal.ReadInt64(p, 56);
        r.Rva = addr >= Base ? addr - Base : addr;
        r.Tag = (uint)Marshal.ReadInt32(p, 72);
        int nl = Marshal.ReadInt32(p, 76);
        r.Name = Marshal.PtrToStringUni(new IntPtr(p.ToInt64() + 84), nl).TrimEnd((char)0);
        return r;
    }

    public static List<SymRec> EnumSymbols(string mask) {
        var list = new List<SymRec>();
        EnumCb cb = (p, s, c) => { list.Add(Read(p)); return true; };
        SymEnumSymbolsW(H, Base, mask, cb, IntPtr.Zero);
        GC.KeepAlive(cb);
        return list;
    }

    public static List<SymRec> EnumTypes(string mask) {
        var list = new List<SymRec>();
        EnumCb cb = (p, s, c) => { list.Add(Read(p)); return true; };
        SymEnumTypesByNameW(H, Base, mask, cb, IntPtr.Zero);
        GC.KeepAlive(cb);
        return list;
    }

    static bool GetU32(uint id, int what, out uint v) {
        IntPtr b = Marshal.AllocHGlobal(8); Marshal.WriteInt64(b, 0);
        bool ok = SymGetTypeInfo(H, Base, id, what, b);
        v = (uint)Marshal.ReadInt32(b); Marshal.FreeHGlobal(b); return ok;
    }
    static bool GetU64(uint id, int what, out ulong v) {
        IntPtr b = Marshal.AllocHGlobal(8); Marshal.WriteInt64(b, 0);
        bool ok = SymGetTypeInfo(H, Base, id, what, b);
        v = (ulong)Marshal.ReadInt64(b); Marshal.FreeHGlobal(b); return ok;
    }
    static string GetName(uint id) {
        IntPtr b = Marshal.AllocHGlobal(8); Marshal.WriteInt64(b, 0);
        string s = null;
        if (SymGetTypeInfo(H, Base, id, TI_GET_SYMNAME, b)) {
            IntPtr sp = Marshal.ReadIntPtr(b);
            if (sp != IntPtr.Zero) { s = Marshal.PtrToStringUni(sp); LocalFree(sp); }
        }
        Marshal.FreeHGlobal(b); return s;
    }
    static uint[] Children(uint id) {
        uint n; if (!GetU32(id, TI_GET_CHILDRENCOUNT, out n) || n == 0) return new uint[0];
        IntPtr b = Marshal.AllocHGlobal((int)(8 + 4 * n));
        Marshal.WriteInt32(b, 0, (int)n); Marshal.WriteInt32(b, 4, 0);
        var res = new uint[0];
        if (SymGetTypeInfo(H, Base, id, TI_FINDCHILDREN, b)) {
            res = new uint[n];
            for (int i = 0; i < n; i++) res[i] = (uint)Marshal.ReadInt32(b, 8 + 4 * i);
        }
        Marshal.FreeHGlobal(b); return res;
    }

    static string BaseTypeName(uint bt, ulong len) {
        switch (bt) {
            case 0: return "notype"; case 1: return "void"; case 2: return "char"; case 3: return "wchar_t";
            case 6: return len == 1 ? "int8" : len == 2 ? "int16" : len == 4 ? "int32" : "int64";
            case 7: return len == 1 ? "uint8" : len == 2 ? "uint16" : len == 4 ? "uint32" : "uint64";
            case 8: return len == 4 ? "float" : "double"; case 10: return "bool";
            case 13: return "long"; case 14: return "ulong"; case 31: return "char16_t"; case 32: return "char32_t";
            default: return "base" + bt + "_" + len;
        }
    }

    public static string TypeName(uint id) { return TypeName(id, 0); }
    static string TypeName(uint id, int depth) {
        if (depth > 12) return "...";
        uint tag; if (!GetU32(id, TI_GET_SYMTAG, out tag)) return "?" + id;
        uint sub; ulong len;
        switch (tag) {
            case 16: { uint bt; GetU32(id, TI_GET_BASETYPE, out bt); GetU64(id, TI_GET_LENGTH, out len); return BaseTypeName(bt, len); }
            case 14: GetU32(id, TI_GET_TYPEID, out sub); return TypeName(sub, depth + 1) + "*";
            case 15: { uint cnt; GetU32(id, TI_GET_TYPEID, out sub); GetU32(id, TI_GET_COUNT, out cnt); return TypeName(sub, depth + 1) + "[" + cnt + "]"; }
            case 13: {
                GetU32(id, TI_GET_TYPEID, out sub);
                var sb = new StringBuilder(TypeName(sub, depth + 1) + " (*)(");
                bool first = true;
                foreach (var c in Children(id)) { uint at; GetU32(c, TI_GET_TYPEID, out at); if (!first) sb.Append(", "); sb.Append(TypeName(at, depth + 1)); first = false; }
                return sb.Append(")").ToString();
            }
            default: { var n = GetName(id); return n ?? ("tag" + tag + "#" + id); }
        }
    }

    // Signature for a Function symbol: its TypeIndex is a FunctionType.
    public static string FuncSig(uint funcTypeId) {
        uint tag; if (!GetU32(funcTypeId, TI_GET_SYMTAG, out tag) || tag != 13) return "";
        uint ret; GetU32(funcTypeId, TI_GET_TYPEID, out ret);
        uint cls; bool member = GetU32(funcTypeId, TI_GET_CLASSPARENTID, out cls) && cls != 0;
        var sb = new StringBuilder(TypeName(ret) + " (" + (member ? "this=" + TypeName(cls) + "*" : ""));
        bool first = !member;
        foreach (var c in Children(funcTypeId)) {
            uint at; GetU32(c, TI_GET_TYPEID, out at);
            if (!first) sb.Append(", "); sb.Append(TypeName(at)); first = false;
        }
        return sb.Append(")").ToString();
    }

    public static string Layout(uint udtId) {
        var sb = new StringBuilder();
        ulong len; GetU64(udtId, TI_GET_LENGTH, out len);
        sb.AppendLine("UDT " + GetName(udtId) + "  sizeof=0x" + len.ToString("X") + " (" + len + ")");
        foreach (var c in Children(udtId)) {
            uint tag; GetU32(c, TI_GET_SYMTAG, out tag);
            if (tag == 7) { // Data
                uint dk; GetU32(c, TI_GET_DATAKIND, out dk);
                uint t; GetU32(c, TI_GET_TYPEID, out t);
                ulong tl; GetU64(t, TI_GET_LENGTH, out tl);
                uint off; bool hasOff = GetU32(c, TI_GET_OFFSET, out off);
                string kind = dk == 7 ? "member" : dk == 8 ? "static" : "datakind" + dk;
                uint bp; string bits = "";
                ulong blen; if (GetU32(c, TI_GET_BITPOSITION, out bp)) { GetU64(c, TI_GET_LENGTH, out blen); bits = " bits[" + bp + ":" + blen + "]"; }
                sb.AppendLine(string.Format("  {0,-7} +0x{1,-5} size=0x{2,-4} {3} {4}{5}", kind, hasOff && dk == 7 ? off.ToString("X") : "-", tl.ToString("X"), TypeName(t), GetName(c), bits));
            } else if (tag == 18) { // BaseClass
                uint off; GetU32(c, TI_GET_OFFSET, out off); uint t; GetU32(c, TI_GET_TYPEID, out t);
                sb.AppendLine("  base    +0x" + off.ToString("X") + " " + (GetName(c) ?? TypeName(t)));
            } else if (tag == 5) { // member function
                uint t; GetU32(c, TI_GET_TYPEID, out t);
                sb.AppendLine("  method  " + GetName(c) + "  " + FuncSig(t));
            } else if (tag == 12 || tag == 11 || tag == 17) {
                sb.AppendLine("  nested(tag" + tag + ") " + GetName(c));
            } else if (tag == 25 /*VTable*/) {
                sb.AppendLine("  vtable");
            }
        }
        return sb.ToString();
    }

    public static string EnumValues(uint enumId) {
        var sb = new StringBuilder();
        sb.AppendLine("ENUM " + GetName(enumId));
        foreach (var c in Children(enumId)) {
            // TI_GET_VALUE returns VARIANT; read low 4 bytes of the union at offset 8
            IntPtr b = Marshal.AllocHGlobal(24); for (int i = 0; i < 24; i++) Marshal.WriteByte(b, i, 0);
            SymGetTypeInfo(H, Base, c, 11, b);
            long v = Marshal.ReadInt64(b, 8);
            short vt = Marshal.ReadInt16(b, 0);
            if (vt == 2 || vt == 18) v = (short)v; else if (vt == 16 || vt == 17) v = (sbyte)v; else if (vt == 3 || vt == 19 || vt == 22 || vt == 23) v = (int)v;
            Marshal.FreeHGlobal(b);
            sb.AppendLine("  " + GetName(c) + " = " + v);
        }
        return sb.ToString();
    }
}
