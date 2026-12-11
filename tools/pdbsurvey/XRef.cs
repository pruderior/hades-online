// Poor-man's static xref over a PE file on disk (read-only): finds direct E8/E9 rel32 calls/jmps
// and RIP-relative disp32 references to given target RVAs, plus absolute 64-bit pointers in data.
// Results are candidates (byte-pattern scan without disassembly); exact-RVA matches make false positives rare.
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

public static class XRef {
    class Sec { public string Name; public uint Va, VSize, Raw, RawSize, Chars; }
    static byte[] img; static List<Sec> secs = new List<Sec>(); static ulong imageBase;
    static ulong[] fStart; static uint[] fSize; static string[] fName;

    public static string Load(string dllPath, string symTsv) {
        img = File.ReadAllBytes(dllPath);
        int pe = BitConverter.ToInt32(img, 0x3C);
        int nsec = BitConverter.ToUInt16(img, pe + 6);
        int optSize = BitConverter.ToUInt16(img, pe + 20);
        int opt = pe + 24;
        imageBase = BitConverter.ToUInt64(img, opt + 24);
        int sh = opt + optSize;
        secs.Clear();
        for (int i = 0; i < nsec; i++) {
            int o = sh + i * 40;
            secs.Add(new Sec { Name = Encoding.ASCII.GetString(img, o, 8).TrimEnd('\0'), VSize = BitConverter.ToUInt32(img, o + 8), Va = BitConverter.ToUInt32(img, o + 12), RawSize = BitConverter.ToUInt32(img, o + 16), Raw = BitConverter.ToUInt32(img, o + 20), Chars = BitConverter.ToUInt32(img, o + 36) });
        }
        var fl = new List<Tuple<ulong, uint, string>>();
        foreach (var line in File.ReadLines(symTsv)) {
            var p = line.Split('\t'); if (p.Length < 4 || p[2] != "5") continue;
            uint sz = Convert.ToUInt32(p[1], 16); if (sz == 0) continue;
            fl.Add(Tuple.Create(Convert.ToUInt64(p[0], 16), sz, p[3]));
        }
        fl.Sort((a, b) => a.Item1.CompareTo(b.Item1));
        fStart = new ulong[fl.Count]; fSize = new uint[fl.Count]; fName = new string[fl.Count];
        for (int i = 0; i < fl.Count; i++) { fStart[i] = fl[i].Item1; fSize[i] = fl[i].Item2; fName[i] = fl[i].Item3; }
        var sb = new StringBuilder("imageBase=0x" + imageBase.ToString("X") + " sections:");
        foreach (var s in secs) sb.Append(" " + s.Name + "@0x" + s.Va.ToString("X"));
        return sb.ToString();
    }

    public static string Hex(uint rva, int len) {
        foreach (var s in secs) if (rva >= s.Va && rva < s.Va + s.VSize) {
            var sb = new StringBuilder();
            for (int i = 0; i < len; i++) { if (i % 16 == 0) sb.Append("\n" + (rva + i).ToString("X6") + ": "); sb.Append(img[s.Raw + rva - s.Va + i].ToString("X2") + " "); }
            return sb.ToString();
        }
        return "?";
    }

    public static string Enclosing(ulong rva) {
        int lo = 0, hi = fStart.Length - 1, best = -1;
        while (lo <= hi) { int m = (lo + hi) / 2; if (fStart[m] <= rva) { best = m; lo = m + 1; } else hi = m - 1; }
        // several symbols may share a start (COMDAT folding); walk back to any that contains rva
        for (int i = best; i >= 0 && i > best - 8; i--) if (rva < fStart[i] + fSize[i]) return fName[i] + "+0x" + (rva - fStart[i]).ToString("X");
        return "?";
    }

    // targets: rva -> label
    public static string Scan(Dictionary<ulong, string> targets) {
        var res = new Dictionary<string, List<string>>();
        foreach (var t in targets.Values) if (!res.ContainsKey(t)) res[t] = new List<string>();
        foreach (var s in secs) {
            bool exec = (s.Chars & 0x20000000) != 0;
            uint n = Math.Min(s.RawSize, s.VSize);
            for (uint i = 0; i + 4 < n; i++) {
                uint fo = s.Raw + i; ulong rva = s.Va + i;
                if (exec) {
                    // rel32 relative to end of 4-byte field (E8/E9 calls/jmps, and RIP-relative disp32 that ends the instruction)
                    int d = BitConverter.ToInt32(img, (int)fo);
                    ulong tgt = (ulong)((long)rva + 4 + d);
                    string lab;
                    if (targets.TryGetValue(tgt, out lab)) {
                        byte op = img[fo - 1];
                        string kind = op == 0xE8 ? "call" : op == 0xE9 ? "jmp" : "ripref(op " + op.ToString("X2") + ")";
                        res[lab].Add(kind + " at 0x" + (rva - 1).ToString("X") + " in " + Enclosing(rva));
                    }
                    // RIP-relative with trailing imm8 / imm32 (e.g. cmp byte [rip+x], imm8; mov dword [rip+x], imm32)
                    foreach (int extra in new int[] { 1, 4 }) {
                        ulong t2 = (ulong)((long)rva + 4 + extra + d);
                        if (targets.TryGetValue(t2, out lab)) res[lab].Add("ripref+imm" + extra + " at 0x" + rva.ToString("X") + " in " + Enclosing(rva));
                    }
                } else if (i + 8 <= n && (i & 7) == 0) {
                    ulong v = BitConverter.ToUInt64(img, (int)fo);
                    if (v > imageBase) { string lab; if (targets.TryGetValue(v - imageBase, out lab)) res[lab].Add("absptr in " + s.Name + " at rva 0x" + rva.ToString("X")); }
                }
            }
        }
        var sb = new StringBuilder();
        foreach (var kv in res) {
            sb.AppendLine("== " + kv.Key + "  (" + kv.Value.Count + " refs)");
            foreach (var r in kv.Value) sb.AppendLine("   " + r);
        }
        return sb.ToString();
    }
}
