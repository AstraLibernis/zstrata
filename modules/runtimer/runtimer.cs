#:property AssemblyName=zstrata-runtimer
#:property PublishAot=false
#:property PublishSingleFile=true
#:property SelfContained=false
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis
// runtimer (zstrata-runtimer, formerly jobrun): run a command inside a Windows job object and report what the OS accounted for the
// whole process tree (children and grandchildren included): wall time, CPU time, memory, I/O,
// page faults, plus a timeline sampled every 100 ms (CPU per logical core, CPU clock, memory,
// GPU). Usage: zstrata-runtimer <outfile-for-stdout> <workdir> <exe> [args...]   (stderr passes through)
// Env (names kept from jobrun): JOBRUN_TIMEOUT_MS (kill the tree after this long), JOBRUN_TIMELINE
//      (write the timeline CSV here), JOBRUN_SAMPLE_MS (sampling interval, default 100).
// Before the run it asks `zstrata-map settings` (next to this exe) for the machine's conditions and
// records them; warnings (battery, power mode, hypervisor...) go to stderr.
// Prints one JSON line to stdout. Fields:
//   wall_ms, user_ms, kernel_ms     from the job's accounting (wall exact; user/kernel split: see CAUTION)
//   peak_job_mb                     peak committed memory of all processes at once (private bytes)
//                                   CAUTION (docs/HYPOTHESES.md H7-H9): Windows books roughly the first
//                                   15.6 ms of every new thread as kernel time, so for a program whose
//                                   threads live under ~100 ms the user/kernel SPLIT is wrong (map's alu
//                                   probe: 42% "kernel", 2-3% really); user + kernel together is right.
//                                   For the real split use zstrata-cpu-counters (kernel share).
//   peak_proc_mb                    largest peak commit of any single process
//   page_faults, read_mb, write_mb  totals for the whole tree
//   samples                         timeline samples taken
//   job_cores_avg / _max            how many cores the job kept busy (its CPU time per wall time, per sample)
//   sys_busy_avg                    whole-machine CPU busy %, averaged (includes everything else running)
//   mhz_avg / mhz_min               actual CPU clock (nominal x % Processor Performance): a sag means throttling
//   ws_peak_mb                      largest sampled working set (RAM actually resident) of the tree
//   gpu_job_max / gpu_sys_max       GPU engine use: by the job's processes / by anything (max %)
//   conditions                      the machine's settings and warnings from zstrata-map settings (null if unavailable)
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;

if (args.Length < 3) { Console.Error.WriteLine("usage: zstrata-runtimer <stdout-file> <workdir> <exe> [args...]"); return 2; }
string outFile = args[0], workDir = args[1];
// A relative program path (zig-out/bin/x.exe) means relative to where the user typed it.
// CreateProcess does not resolve one with forward slashes, so make it absolute here.
string exe = args[2];
if (!Path.IsPathRooted(exe) && (exe.Contains('/') || exe.Contains('\\'))) exe = Path.GetFullPath(exe);
var cmd = new StringBuilder(Native.Quote(exe));
for (int i = 3; i < args.Length; i++) { cmd.Append(' '); cmd.Append(Native.Quote(args[i])); }
long timeoutMs = long.TryParse(Environment.GetEnvironmentVariable("JOBRUN_TIMEOUT_MS"), out var tms) ? tms : 0;
int sampleMs = int.TryParse(Environment.GetEnvironmentVariable("JOBRUN_SAMPLE_MS"), out var sms) && sms > 0 ? sms : 100;
string? timelinePath = Environment.GetEnvironmentVariable("JOBRUN_TIMELINE");

// The machine's conditions, read before the run (outside the measured window).
string conditions = Conditions.Read();

IntPtr job = Native.CreateJobObject(IntPtr.Zero, null);
var ext = new Native.JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
ext.BasicLimitInformation.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
Native.SetInformationJobObject(job, 9, ref ext, Marshal.SizeOf(ext));

var sampler = new Sampler(job);
sampler.Prime(); // rate counters need a first reading before the run starts

var sa = new Native.SECURITY_ATTRIBUTES { nLength = Marshal.SizeOf<Native.SECURITY_ATTRIBUTES>(), bInheritHandle = true };
IntPtr hOut = Native.CreateFile(Path.GetFullPath(outFile), 0x40000000, 1, ref sa, 2 /*CREATE_ALWAYS*/, 0x80, IntPtr.Zero);
if (hOut == new IntPtr(-1)) throw new Win32Exception();
var si = new Native.STARTUPINFO { cb = Marshal.SizeOf<Native.STARTUPINFO>(), dwFlags = 0x100,
    hStdInput = Native.GetStdHandle(-10), hStdOutput = hOut, hStdError = Native.GetStdHandle(-12) };
var sw = Stopwatch.StartNew();
if (!Native.CreateProcess(null, cmd, IntPtr.Zero, IntPtr.Zero, true, 0x4 /*CREATE_SUSPENDED*/, IntPtr.Zero, workDir, ref si, out var pi))
{
    // Read the error before anything else: the first use of Console.Error makes Windows calls
    // of its own and overwrites it ("The operation completed successfully").
    var startError = new Win32Exception();
    Console.Error.WriteLine($"zstrata-runtimer: could not start {exe}: {startError.Message}");
    return 2;
}
if (!Native.AssignProcessToJobObject(job, pi.hProcess)) throw new Win32Exception();
Native.ResumeThread(pi.hThread);
Native.CloseHandle(hOut);

// wait until the job has no active processes (the launched process may exit before its children),
// sampling the timeline on the way
var acct = new Native.JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION();
bool timedOut = false;
long nextSample = sampleMs;
while (true)
{
    Native.QueryInformationJobObject(job, 8, ref acct, Marshal.SizeOf(acct), IntPtr.Zero);
    if (acct.Basic.ActiveProcesses == 0) break;
    long now = sw.ElapsedMilliseconds;
    if (now >= nextSample) { sampler.Sample(now, acct.Basic.TotalUserTime + acct.Basic.TotalKernelTime); nextSample += sampleMs; }
    if (timeoutMs > 0 && now > timeoutMs) { Native.TerminateJobObject(job, 0xDEAD); timedOut = true; }
    Thread.Sleep(5);
}
long wall = sw.ElapsedMilliseconds;
Native.GetExitCodeProcess(pi.hProcess, out uint exit);
if (timedOut) exit = 0xDEAD;
Native.QueryInformationJobObject(job, 9, ref ext, Marshal.SizeOf(ext), IntPtr.Zero);
Native.QueryInformationJobObject(job, 8, ref acct, Marshal.SizeOf(acct), IntPtr.Zero);
sampler.Close();
if (timelinePath != null) File.WriteAllText(timelinePath, sampler.Csv());

var inv = CultureInfo.InvariantCulture;
string F(double v) => v.ToString("0.0", inv);
var b = acct.Basic;
Console.WriteLine("{" +
    $"\"timeout\":{(timedOut ? "true" : "false")},\"exit\":{(int)exit},\"wall_ms\":{wall}," +
    $"\"user_ms\":{b.TotalUserTime / 10000},\"kernel_ms\":{b.TotalKernelTime / 10000}," +
    $"\"peak_job_mb\":{F(ext.PeakJobMemoryUsed / 1048576.0)},\"peak_proc_mb\":{F(ext.PeakProcessMemoryUsed / 1048576.0)}," +
    $"\"procs\":{b.TotalProcesses},\"page_faults\":{b.TotalPageFaultCount}," +
    $"\"read_mb\":{F(acct.Io.ReadTransferCount / 1048576.0)},\"write_mb\":{F(acct.Io.WriteTransferCount / 1048576.0)}," +
    sampler.SummaryJson() + ",\"conditions\":" + conditions + "}");
return 0;

/// The suite's shared verdict on the machine's settings, from zstrata-map (one implementation
/// for every module): `zstrata-map settings` prints one JSON object.
static class Conditions
{
    public static string Read()
    {
        string map = Path.Combine(AppContext.BaseDirectory, "zstrata-map.exe");
        if (!File.Exists(map)) { Console.Error.WriteLine("runtimer: zstrata-map.exe not next to this exe; conditions not recorded"); return "null"; }
        try
        {
            var psi = new ProcessStartInfo(map, "settings") { RedirectStandardOutput = true, RedirectStandardError = true, UseShellExecute = false, CreateNoWindow = true };
            using var p = Process.Start(psi)!;
            var outTask = p.StandardOutput.ReadToEndAsync();
            var errTask = p.StandardError.ReadToEndAsync();
            if (!p.WaitForExit(10000)) { p.Kill(); return "null"; }
            string line = outTask.Result.Trim();
            _ = errTask.Result;
            using var doc = System.Text.Json.JsonDocument.Parse(line); // only well-formed JSON goes into our line
            if (doc.RootElement.TryGetProperty("warnings", out var w))
                foreach (var m in w.EnumerateArray()) Console.Error.WriteLine("runtimer: WARNING " + m.GetString());
            return line;
        }
        catch (Exception e) { Console.Error.WriteLine("runtimer: conditions not recorded (" + e.Message + ")"); return "null"; }
    }
}

/// Samples the job and the machine: job CPU (exact, from accounting), per-core busy %, CPU clock,
/// the job's memory, GPU engine use. Uses PDH (Windows performance counters) and the job's process list.
sealed class Sampler
{
    readonly IntPtr job;
    IntPtr query, cCores, cPerf, cFreq, cGpu;
    readonly List<string> rows = new();
    readonly Dictionary<uint, IntPtr> handles = new();
    string[] coreNames = Array.Empty<string>();
    long lastT, lastCpu100ns;
    int n;
    double sumJobCores, maxJobCores, sumSys, sumMhz, minMhz = double.MaxValue, maxWs, maxGpuJob, maxGpuSys;

    public Sampler(IntPtr job) { this.job = job; }

    public void Prime()
    {
        if (Native.PdhOpenQuery(null, IntPtr.Zero, out query) != 0) { query = IntPtr.Zero; return; }
        Native.PdhAddEnglishCounter(query, @"\Processor(*)\% Processor Time", IntPtr.Zero, out cCores);
        Native.PdhAddEnglishCounter(query, @"\Processor Information(_Total)\% Processor Performance", IntPtr.Zero, out cPerf);
        Native.PdhAddEnglishCounter(query, @"\Processor Information(_Total)\Processor Frequency", IntPtr.Zero, out cFreq);
        Native.PdhAddEnglishCounter(query, @"\GPU Engine(*)\Utilization Percentage", IntPtr.Zero, out cGpu);
        Native.PdhCollectQueryData(query);
    }

    public void Sample(long tMs, long cpu100ns)
    {
        if (query == IntPtr.Zero) return;
        Native.PdhCollectQueryData(query);
        // job CPU over this interval, in cores
        double jobCores = tMs > lastT ? (cpu100ns - lastCpu100ns) / 10000.0 / (tMs - lastT) : 0;
        lastT = tMs; lastCpu100ns = cpu100ns;
        // per-core busy % (machine-wide)
        var cores = Native.Array(cCores);
        var named = cores.Where(c => c.name != "_Total").OrderBy(c => int.TryParse(c.name, out var k) ? k : 999).ToList();
        if (coreNames.Length == 0) coreNames = named.Select(c => c.name).ToArray();
        double sys = cores.FirstOrDefault(c => c.name == "_Total").value;
        double mhz = Native.Value(cFreq) * Native.Value(cPerf) / 100.0;
        // job processes: memory, and their GPU use
        var pids = JobPids();
        double ws = 0, priv = 0;
        foreach (var pid in pids)
        {
            if (!handles.TryGetValue(pid, out var h)) { h = Native.OpenProcess(0x1000 /*QUERY_LIMITED_INFORMATION*/, false, pid); handles[pid] = h; }
            if (h == IntPtr.Zero) continue;
            var pmc = new Native.PROCESS_MEMORY_COUNTERS_EX { cb = (uint)Marshal.SizeOf<Native.PROCESS_MEMORY_COUNTERS_EX>() };
            if (Native.K32GetProcessMemoryInfo(h, ref pmc, pmc.cb)) { ws += (double)pmc.WorkingSetSize; priv += (double)pmc.PrivateUsage; }
        }
        double gpuJob = 0, gpuSys = 0;
        foreach (var g in Native.Array(cGpu))
        {
            gpuSys = Math.Max(gpuSys, g.value);
            foreach (var pid in pids) if (g.name.StartsWith($"pid_{pid}_")) gpuJob = Math.Max(gpuJob, g.value);
        }
        n++;
        sumJobCores += jobCores; maxJobCores = Math.Max(maxJobCores, jobCores);
        sumSys += sys; sumMhz += mhz; if (mhz > 0) minMhz = Math.Min(minMhz, mhz);
        maxWs = Math.Max(maxWs, ws); maxGpuJob = Math.Max(maxGpuJob, gpuJob); maxGpuSys = Math.Max(maxGpuSys, gpuSys);
        var inv = CultureInfo.InvariantCulture;
        rows.Add(string.Join(",", new[] { tMs.ToString(inv), jobCores.ToString("0.00", inv), sys.ToString("0.0", inv) }
            .Concat(named.Select(c => c.value.ToString("0", inv)))
            .Concat(new[] { mhz.ToString("0", inv), (priv / 1048576).ToString("0", inv), (ws / 1048576).ToString("0", inv),
                            gpuJob.ToString("0.0", inv), gpuSys.ToString("0.0", inv) })));
    }

    List<uint> JobPids()
    {
        const int max = 256;
        var buf = Marshal.AllocHGlobal(8 + 8 * max);
        try
        {
            if (!Native.QueryInformationJobObject(job, 3, buf, 8 + 8 * max, IntPtr.Zero)) return new();
            int count = Marshal.ReadInt32(buf, 4);
            var list = new List<uint>(count);
            for (int i = 0; i < count; i++) list.Add((uint)Marshal.ReadInt64(buf, 8 + 8 * i));
            return list;
        }
        finally { Marshal.FreeHGlobal(buf); }
    }

    public void Close()
    {
        foreach (var h in handles.Values) if (h != IntPtr.Zero) Native.CloseHandle(h);
        if (query != IntPtr.Zero) Native.PdhCloseQuery(query);
    }

    public string Csv() =>
        "t_ms,job_cores,sys_busy_pct," + string.Join(",", coreNames.Select(c => "core" + c)) +
        ",mhz,private_mb,working_set_mb,gpu_job_pct,gpu_sys_pct\n" + string.Join("\n", rows) + "\n";

    public string SummaryJson()
    {
        var inv = CultureInfo.InvariantCulture;
        string F(double v) => v.ToString("0.0", inv);
        if (n == 0) return "\"samples\":0";
        return $"\"samples\":{n},\"job_cores_avg\":{(sumJobCores / n).ToString("0.00", inv)},\"job_cores_max\":{maxJobCores.ToString("0.00", inv)}," +
               $"\"sys_busy_avg\":{F(sumSys / n)},\"mhz_avg\":{(sumMhz / n).ToString("0", inv)},\"mhz_min\":{(minMhz == double.MaxValue ? 0 : minMhz).ToString("0", inv)}," +
               $"\"ws_peak_mb\":{F(maxWs / 1048576)},\"gpu_job_max\":{F(maxGpuJob)},\"gpu_sys_max\":{F(maxGpuSys)}";
    }
}

static class Native
{
    public static string Quote(string a) => a.Length > 0 && a.IndexOfAny([' ', '\t', '"']) < 0 ? a : "\"" + a.Replace("\"", "\\\"") + "\"";

    // ---- PDH helpers ----
    const uint FMT_DOUBLE_NOCAP = 0x00000200 | 0x00008000; // double, allow > 100 (turbo clocks)
    public static double Value(IntPtr counter)
    {
        if (counter == IntPtr.Zero) return 0;
        return PdhGetFormattedCounterValue(counter, FMT_DOUBLE_NOCAP, out _, out var v) == 0 && v.CStatus == 0 ? v.doubleValue : 0;
    }
    public static List<(string name, double value)> Array(IntPtr counter)
    {
        var res = new List<(string, double)>();
        if (counter == IntPtr.Zero) return res;
        uint size = 0;
        PdhGetFormattedCounterArray(counter, FMT_DOUBLE_NOCAP, ref size, out _, IntPtr.Zero);
        if (size == 0) return res;
        var buf = Marshal.AllocHGlobal((int)size);
        try
        {
            if (PdhGetFormattedCounterArray(counter, FMT_DOUBLE_NOCAP, ref size, out uint count, buf) != 0) return res;
            int item = Marshal.SizeOf<PDH_FMT_COUNTERVALUE_ITEM>();
            for (int i = 0; i < count; i++)
            {
                var it = Marshal.PtrToStructure<PDH_FMT_COUNTERVALUE_ITEM>(buf + i * item);
                res.Add((Marshal.PtrToStringUni(it.szName) ?? "", it.FmtValue.CStatus == 0 ? it.FmtValue.doubleValue : 0));
            }
        }
        finally { Marshal.FreeHGlobal(buf); }
        return res;
    }

    [StructLayout(LayoutKind.Explicit)] public struct PDH_FMT_COUNTERVALUE { [FieldOffset(0)] public uint CStatus; [FieldOffset(8)] public double doubleValue; }
    [StructLayout(LayoutKind.Sequential)] public struct PDH_FMT_COUNTERVALUE_ITEM { public IntPtr szName; public PDH_FMT_COUNTERVALUE FmtValue; }
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)] public static extern uint PdhOpenQuery(string? src, IntPtr user, out IntPtr query);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)] public static extern uint PdhAddEnglishCounter(IntPtr query, string path, IntPtr user, out IntPtr counter);
    [DllImport("pdh.dll")] public static extern uint PdhCollectQueryData(IntPtr query);
    [DllImport("pdh.dll")] public static extern uint PdhCloseQuery(IntPtr query);
    [DllImport("pdh.dll")] public static extern uint PdhGetFormattedCounterValue(IntPtr counter, uint fmt, out uint type, out PDH_FMT_COUNTERVALUE value);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)] public static extern uint PdhGetFormattedCounterArray(IntPtr counter, uint fmt, ref uint size, out uint count, IntPtr buf);

    // ---- process / job ----
    [StructLayout(LayoutKind.Sequential)] public struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public bool bInheritHandle; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct STARTUPINFO
    {
        public int cb; public string? lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)] public struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
    {
        public long TotalUserTime, TotalKernelTime, ThisPeriodTotalUserTime, ThisPeriodTotalKernelTime;
        public uint TotalPageFaultCount, TotalProcesses, ActiveProcesses, TotalTerminatedProcesses;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct IO_COUNTERS { public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount, ReadTransferCount, WriteTransferCount, OtherTransferCount; }
    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION { public JOBOBJECT_BASIC_ACCOUNTING_INFORMATION Basic; public IO_COUNTERS Io; }
    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit; public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize; public uint ActiveProcessLimit;
        public UIntPtr Affinity; public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation; public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_MEMORY_COUNTERS_EX
    {
        public uint cb, PageFaultCount;
        public UIntPtr PeakWorkingSetSize, WorkingSetSize, QuotaPeakPagedPoolUsage, QuotaPagedPoolUsage,
            QuotaPeakNonPagedPoolUsage, QuotaNonPagedPoolUsage, PagefileUsage, PeakPagefileUsage, PrivateUsage;
    }
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)] public static extern IntPtr CreateJobObject(IntPtr a, string? name);
    [DllImport("kernel32", SetLastError = true)] public static extern bool SetInformationJobObject(IntPtr job, int cls, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, int len);
    [DllImport("kernel32", SetLastError = true)] public static extern bool QueryInformationJobObject(IntPtr job, int cls, ref JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION info, int len, IntPtr ret);
    [DllImport("kernel32", SetLastError = true)] public static extern bool QueryInformationJobObject(IntPtr job, int cls, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, int len, IntPtr ret);
    [DllImport("kernel32", SetLastError = true)] public static extern bool QueryInformationJobObject(IntPtr job, int cls, IntPtr info, int len, IntPtr ret);
    [DllImport("kernel32", SetLastError = true)] public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr proc);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool CreateProcess(string? app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string? cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr CreateFile(string name, uint access, uint share, ref SECURITY_ATTRIBUTES sa, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32", SetLastError = true)] public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32", SetLastError = true)] public static extern bool K32GetProcessMemoryInfo(IntPtr h, ref PROCESS_MEMORY_COUNTERS_EX pmc, uint cb);
    [DllImport("kernel32")] public static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32")] public static extern uint ResumeThread(IntPtr h);
    [DllImport("kernel32")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32")] public static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32")] public static extern bool GetExitCodeProcess(IntPtr h, out uint code);
}
