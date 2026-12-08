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
//   mhz_avg / mhz_min               actual CPU clock (nominal x % Processor Performance): a sag means throttling.
//                                   mhz_avg counts idle samples too (H15), so a mostly idle run reads low
//   mhz_busy_avg                    the clock weighted by the job's busy cores: the speed the job ran at
//   ws_peak_mb                      largest sampled working set (RAM actually resident) of the tree
//   gpu_job_max / gpu_sys_max       GPU engine use: by the job's processes / by anything (max %)
//   curves                          the timeline as features a program can read (H16), one object per metric:
//                                   cores, machine_cores, clock_ghz, committed_mb, resident_mb, gpu_pct,
//                                   gpu_machine_pct. Each has unit, n, start, end, mean, p5, p50, p95,
//                                   high {v, t_ms}, low {v, t_ms}, time_near_high (share of samples within
//                                   10% of the range of the high: a plateau vs a brief peak), tolerance, and
//                                     phases  [{k:"flat", t0, t1, v, spread} | {k:"rise"|"fall", t0, t1, v0, v1}]
//                                             the curve as at most 12 straight pieces (Ramer-Douglas-Peucker on
//                                             a median-of-3 copy; tolerance = max(floor, 5% of range), doubled
//                                             until 12 or fewer); flat levels and spreads from the raw samples
//                                     events  [{k:"dip"|"spike"|"blip", t_ms, v, depth, dur_ms}]: a dip or spike
//                                             is down-and-back (up-and-back) within 1 s; a blip is one sample off
//                                             the curve (for cores mostly Windows' 15.6 ms accounting tick)
//                                   Times are ms from the start; a step is placed within one sample.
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
// At full load (as many busy threads as logical cores) a normal-priority sampler waits behind
// the job and its 100 ms samples stretch to 160-195 ms (docs/HYPOTHESES.md H17). It sleeps
// between samples, so running above normal takes almost nothing from the job.
Thread.CurrentThread.Priority = ThreadPriority.AboveNormal;
while (true)
{
    Native.QueryInformationJobObject(job, 8, ref acct, Marshal.SizeOf(acct), IntPtr.Zero);
    if (acct.Basic.ActiveProcesses == 0) break;
    long now = sw.ElapsedMilliseconds;
    if (now >= nextSample)
    {
        sampler.Sample(now, acct.Basic.TotalUserTime + acct.Basic.TotalKernelTime);
        // Never catch up with back-to-back samples after a late one (the first PDH read can
        // take ~0.7 s): rates over 16-40 ms intervals are noise at Windows' 15.6 ms accounting.
        nextSample = Math.Max(nextSample + sampleMs, sw.ElapsedMilliseconds + sampleMs / 2);
    }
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
    sampler.SummaryJson() + "," + Curves.Json(sampler.Samples) + ",\"conditions\":" + conditions + "}");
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
    /// Every sample as numbers, for the curve features (see Curves).
    public readonly List<Sample> Samples = new();
    double sumMhzBusy, sumBusy;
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
        Samples.Add(new Sample(tMs, jobCores, sys / 100.0 * named.Count, mhz, priv / 1048576, ws / 1048576, gpuJob, gpuSys));
        sumMhzBusy += mhz * jobCores; sumBusy += jobCores;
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
               $"\"mhz_busy_avg\":{(sumBusy > 0 ? sumMhzBusy / sumBusy : 0).ToString("0", inv)}," +
               $"\"ws_peak_mb\":{F(maxWs / 1048576)},\"gpu_job_max\":{F(maxGpuJob)},\"gpu_sys_max\":{F(maxGpuSys)}";
    }
}

/// One timeline sample, as numbers. SysCores: the whole machine's busy share in cores (this run included).
readonly record struct Sample(long T, double JobCores, double SysCores, double Mhz, double PrivMb, double WsMb, double GpuJob, double GpuSys);

/// The timeline as features a program or a model can read, not a picture: per metric the level
/// (start, end, mean, percentiles), the high and low points with their times, the run cut into
/// straight phases (rise / fall / flat) and the short dips and spikes that return to the level.
///
/// Phases: Ramer-Douglas-Peucker on (time, value), the tolerance a share of the metric's range
/// (5%, doubled until there are at most 12 phases) but never under the metric's own noise floor.
/// A piece that changes by no more than the tolerance is flat (its mean and spread); otherwise a
/// rise or fall (its two end values). Adjacent flats within the tolerance merge.
static class Curves
{
    sealed record Metric(string Key, string Unit, Func<Sample, double> Get, double Floor, string Fmt);

    static readonly Metric[] All =
    {
        new("cores", "cores", s => s.JobCores, 0.10, "0.00"),
        new("machine_cores", "cores", s => s.SysCores, 0.10, "0.00"),
        new("clock_ghz", "GHz", s => s.Mhz / 1000, 0.05, "0.00"),
        new("committed_mb", "MB", s => s.PrivMb, 2, "0"),
        new("resident_mb", "MB", s => s.WsMb, 2, "0"),
        new("gpu_pct", "%", s => s.GpuJob, 1, "0.0"),
        new("gpu_machine_pct", "%", s => s.GpuSys, 1, "0.0"),
    };

    const int MaxPhases = 12;
    const long EventMs = 1000; // a dip or spike: down and back (or up and back) within this

    public static string Json(List<Sample> s)
    {
        var sb = new StringBuilder("\"curves\":{");
        for (int m = 0; m < All.Length; m++)
        {
            if (m > 0) sb.Append(',');
            sb.Append('"').Append(All[m].Key).Append("\":");
            Metric1(sb, s, All[m]);
        }
        return sb.Append('}').ToString();
    }

    record Phase(string Kind, int I0, int I1, double V0, double V1, double Level, double Spread);

    static void Metric1(StringBuilder sb, List<Sample> s, Metric m)
    {
        var inv = CultureInfo.InvariantCulture;
        string V(double x) => x.ToString(m.Fmt, inv);
        sb.Append("{\"unit\":\"").Append(m.Unit).Append('"');
        if (s.Count == 0) { sb.Append(",\"n\":0}"); return; }
        double[] v = s.Select(m.Get).ToArray();
        long[] t = s.Select(x => x.T).ToArray();
        int hi = 0, lo = 0;
        for (int i = 1; i < v.Length; i++) { if (v[i] > v[hi]) hi = i; if (v[i] < v[lo]) lo = i; }
        var sorted = v.OrderBy(x => x).ToArray();
        double P(double q) => sorted[(int)Math.Round(q * (sorted.Length - 1))];
        double high = v[hi], low = v[lo];
        sb.Append($",\"n\":{v.Length},\"start\":{V(v[0])},\"end\":{V(v[^1])},\"mean\":{V(v.Average())}");
        sb.Append($",\"p5\":{V(P(0.05))},\"p50\":{V(P(0.5))},\"p95\":{V(P(0.95))}");
        sb.Append($",\"high\":{{\"v\":{V(high)},\"t_ms\":{t[hi]}}},\"low\":{{\"v\":{V(low)},\"t_ms\":{t[lo]}}}");
        // share of the run spent near its high (within 10% of the range): a plateau vs a brief peak
        double near = high - 0.1 * (high - low);
        sb.Append($",\"time_near_high\":{(v.Count(x => x >= near) / (double)v.Length).ToString("0.00", inv)}");

        var (phases, tol, sm) = Segment(v, m.Floor);
        sb.Append($",\"tolerance\":{V(tol)},\"phases\":[");
        for (int p = 0; p < phases.Count; p++)
        {
            var ph = phases[p];
            if (p > 0) sb.Append(',');
            sb.Append($"{{\"k\":\"{ph.Kind}\",\"t0\":{t[ph.I0]},\"t1\":{t[ph.I1]}");
            sb.Append(ph.Kind == "flat" ? $",\"v\":{V(ph.Level)},\"spread\":{V(ph.Spread)}}}" : $",\"v0\":{V(ph.V0)},\"v1\":{V(ph.V1)}}}");
        }
        sb.Append("],\"events\":[");
        var events = new List<(long T, string Json)>();
        // a blip: one sample off the curve by more than the tolerance and left out of the phases
        // (for cores this is mostly Windows' 15.6 ms accounting tick: 4 threads in a 100 ms
        // sample can read 0.4-0.6 cores off; for the GPU it can be real)
        for (int i = 1; i + 1 < v.Length; i++)
            if (Math.Abs(v[i] - sm[i]) > tol)
                events.Add((t[i], $"{{\"k\":\"blip\",\"t_ms\":{t[i]},\"v\":{V(v[i])},\"depth\":{V(Math.Abs(v[i] - sm[i]))},\"dur_ms\":{t[i + 1] - t[i - 1]}}}"));
        // fall then rise (a dip) or rise then fall (a spike), optionally with a short flat between,
        // short overall and back to within the tolerance of where it started
        for (int p = 0; p + 1 < phases.Count; p++)
        {
            int q = p + 1;
            if (phases[q].Kind == "flat" && q + 1 < phases.Count && t[phases[q].I1] - t[phases[q].I0] <= EventMs / 2) q++;
            var a = phases[p]; var b = phases[q];
            bool dip = a.Kind == "fall" && b.Kind == "rise", spike = a.Kind == "rise" && b.Kind == "fall";
            if (!(dip || spike) || t[b.I1] - t[a.I0] > EventMs || Math.Abs(b.V1 - a.V0) > tol) continue;
            int ex = a.I0;
            for (int i = a.I0; i <= b.I1; i++) if (dip ? sm[i] < sm[ex] : sm[i] > sm[ex]) ex = i;
            events.Add((t[ex], $"{{\"k\":\"{(dip ? "dip" : "spike")}\",\"t_ms\":{t[ex]},\"v\":{V(sm[ex])},\"depth\":{V(Math.Abs(sm[ex] - a.V0))},\"dur_ms\":{t[b.I1] - t[a.I0]}}}"));
            p = q - 1;
        }
        sb.Append(string.Join(",", events.OrderBy(e => e.T).Select(e => e.Json))).Append("]}");
    }

    /// Phases are found on a median-of-3 copy of the curve: it drops one-sample outliers (reported
    /// as blips) but keeps a step sharp, so a lone noisy sample cannot split a flat into a
    /// rise and a slow fall (docs/HYPOTHESES.md H16). Flat levels and spreads use the raw samples.
    static (List<Phase>, double, double[]) Segment(double[] v, double floor)
    {
        var sm = new double[v.Length];
        for (int i = 0; i < v.Length; i++)
            sm[i] = i == 0 || i == v.Length - 1 ? v[i]
                  : Math.Max(Math.Min(v[i - 1], v[i]), Math.Min(Math.Max(v[i - 1], v[i]), v[i + 1]));
        double range = sm.Max() - sm.Min();
        double tol = Math.Max(floor, 0.05 * range);
        while (true)
        {
            var ph = Build(sm, v, Rdp(sm, tol), tol);
            if (ph.Count <= MaxPhases) return (ph, tol, sm);
            tol *= 2;
        }
    }

    /// Breakpoints (sample indices, first and last included) of a Ramer-Douglas-Peucker
    /// simplification; time is the sample index (samples are evenly spaced).
    static List<int> Rdp(double[] v, double tol)
    {
        var keep = new SortedSet<int> { 0, v.Length - 1 };
        var todo = new Stack<(int, int)>();
        todo.Push((0, v.Length - 1));
        while (todo.Count > 0)
        {
            var (a, b) = todo.Pop();
            if (b - a < 2) continue;
            int worst = -1; double far = tol;
            for (int i = a + 1; i < b; i++)
            {
                double line = v[a] + (v[b] - v[a]) * (i - a) / (b - a);
                double d = Math.Abs(v[i] - line);
                if (d > far) { far = d; worst = i; }
            }
            if (worst < 0) continue;
            keep.Add(worst);
            todo.Push((a, worst));
            todo.Push((worst, b));
        }
        return keep.ToList();
    }

    /// `v` is the smoothed curve the cuts were made on; `raw` gives flat levels and spreads.
    static List<Phase> Build(double[] v, double[] raw, List<int> cut, double tol)
    {
        var list = new List<Phase>();
        if (cut.Count == 1) cut.Add(cut[0]); // a single sample: one flat phase
        for (int k = 0; k + 1 < cut.Count; k++)
        {
            int a = cut[k], b = cut[k + 1];
            if (Math.Abs(v[b] - v[a]) <= tol)
            {
                var seg = raw[a..(b + 1)];
                var ph = new Phase("flat", a, b, v[a], v[b], seg.Average(), seg.Max() - seg.Min());
                // merge with a previous flat at the same level
                if (list.Count > 0 && list[^1].Kind == "flat" && Math.Abs(list[^1].Level - ph.Level) <= tol)
                {
                    var prev = list[^1];
                    var all = raw[prev.I0..(b + 1)];
                    list[^1] = prev with { I1 = b, V1 = v[b], Level = all.Average(), Spread = all.Max() - all.Min() };
                }
                else list.Add(ph);
            }
            else
            {
                string kind = v[b] > v[a] ? "rise" : "fall";
                // consecutive pieces in the same direction are one rise or fall
                if (list.Count > 0 && list[^1].Kind == kind) list[^1] = list[^1] with { I1 = b, V1 = v[b] };
                else list.Add(new Phase(kind, a, b, v[a], v[b], 0, 0));
            }
        }
        return list;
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
