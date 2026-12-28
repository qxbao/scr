#requires -Version 5.1
[CmdletBinding()]
param(
    [string[]]$Path,
    [string[]]$TopPath = @(),
    [string]$Type = 'Image,Video',
    [string[]]$Exclude = @(),
    [string[]]$ExcludeLike = @('claude', 'codex', 'gemini', 'antigravity'),
    [string[]]$ExcludeFileLike = @(),
    [switch]$NoPrune,
    [int]$MinSizeKB = 0,
    [switch]$IncludeRemovable,
    [switch]$KnownFolders,
    [switch]$Upload,
    [string]$Prefix = "media/$env:COMPUTERNAME",
    [int]$Concurrency = 0,
    [int]$MaxMbps = 0,
    [switch]$FullSpeed,
    [switch]$AllowMetered,
    [string]$Report,
    [int]$Limit = 0,
    [switch]$Progress,
    [switch]$Detail,
    [switch]$Zip,
    [string]$ZipName = "media-$env:COMPUTERNAME-$(Get-Date -Format yyyyMMdd-HHmmss).zip",
    [string]$ZipDir
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Response($body) {
    $json = ConvertTo-Json -InputObject $body -Depth 5 -Compress
    [regex]::Replace($json, '[^\x20-\x7e]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    '{"code":501}'
    exit 2
}

$source = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Xml.Linq;
using Microsoft.Win32.SafeHandles;

namespace MediaR2 {

public static unsafe class Native {
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    public struct FindData {
        public uint Attr; public long Created, Accessed, Written;
        public uint SizeHigh, SizeLow, Tag, Reserved;
        public fixed char Name[260]; public fixed char Alt[14];
    }
    [StructLayout(LayoutKind.Sequential)]
    struct MemStatus { public uint Len, Load; public ulong Total, Avail, TotalPage, AvailPage, TotalVirt, AvailVirt, Ext; }

    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr FindFirstFileExW(string name, int level, void* data, int op, IntPtr filter, int flags);
    [DllImport("kernel32", SetLastError = true)] public static extern bool FindNextFileW(IntPtr h, void* data);
    [DllImport("kernel32")] public static extern bool FindClose(IntPtr h);
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint mode, uint flags, IntPtr tmpl);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, int* inBuf, int inLen, int* outBuf, int outLen, out int ret, IntPtr ov);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool GetFileTime(SafeFileHandle h, IntPtr c, IntPtr a, out long w);
    [DllImport("kernel32")] static extern bool GlobalMemoryStatusEx(ref MemStatus m);

    public static string Long(string p) {
        if (p.StartsWith(@"\\?\")) return p;
        return p.StartsWith(@"\\") ? @"\\?\UNC\" + p.Substring(2) : @"\\?\" + p;
    }

    static int FileCode(int win32) {
        switch (win32) {
            case 2: case 3: return 404;
            case 5: return 403;
            case 32: case 33: return 423;
            default: return 500;
        }
    }

    public static FileStream OpenRead(string path) {
        SafeFileHandle h = CreateFileW(Long(path), 0x80000000, 7, IntPtr.Zero, 3, 0x48000000, IntPtr.Zero);
        if (h.IsInvalid) throw new CodeException(FileCode(Marshal.GetLastWin32Error()), true);
        return new FileStream(h, FileAccess.Read, 4096, true);
    }
    public static long WriteTime(FileStream f) {
        long t;
        if (!GetFileTime(f.SafeFileHandle, IntPtr.Zero, IntPtr.Zero, out t)) throw new CodeException(500, true);
        return t;
    }

    public static bool IsHdd(string root) {
        if (root.Length < 2 || root[1] != ':') return false;
        using (SafeFileHandle h = CreateFileW(@"\\.\" + root.Substring(0, 2), 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
            if (h.IsInvalid) return false;
            int* q = stackalloc int[3]; int* r = stackalloc int[3]; int n;
            q[0] = 7; q[1] = 0; q[2] = 0; r[2] = 0;
            return DeviceIoControl(h, 0x2D1400, q, 12, r, 12, out n, IntPtr.Zero) && (r[2] & 0xFF) != 0;
        }
    }
    public static long FreeRamMB() {
        MemStatus m = new MemStatus(); m.Len = (uint)Marshal.SizeOf(typeof(MemStatus));
        return GlobalMemoryStatusEx(ref m) ? (long)(m.Avail >> 20) : 4096;
    }

    [ComImport, Guid("DCB00008-570F-4A9B-8D69-199FDBA5723B"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface INetworkCostManager { void GetCost(out uint cost, IntPtr dest); }
    public static bool IsMetered() {
        try {
            object o = Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("DCB00C01-570F-4A9B-8D69-199FDBA5723B")));
            uint c; ((INetworkCostManager)o).GetCost(out c, IntPtr.Zero);
            return (c & 6) != 0;
        } catch { return false; }
    }
}

public sealed class MediaFile {
    public string Path; public long Length; public long Written;
    public DateTime ModifiedUtc { get { return DateTime.FromFileTimeUtc(Written); } }
}
public sealed class Area { public string Path; public long Bytes; public int Count; }
public sealed class ScanResult {
    public List<MediaFile> Files = new List<MediaFile>();
    public long Bytes, Dirs, Entries, Pruned, Links, Denied, CloudOnly, TooSmall, NameSkipped;
}

public static unsafe class Scanner {
    sealed class Pool {
        public ConcurrentStack<string> Work = new ConcurrentStack<string>();
        public SemaphoreSlim Signal = new SemaphoreSlim(0);
        public int Pending; public int Threads; public bool Recurse = true;
    }

    static ulong Pack(char* s, int n) {
        if (n < 1 || n > 8) return 0;
        ulong v = 0;
        for (int i = 0; i < n; i++) {
            char c = s[i];
            if (c > 127) return 0;
            if (c >= 'A' && c <= 'Z') c = (char)(c + 32);
            v = (v << 8) | c;
        }
        return v;
    }

    public static Task<ScanResult> Start(string[] roots, bool[] recurse, int[] threads, string[] exts, string[] skipAny, string[] skipTop, long min, bool markers, CancellationToken ct) {
        return Task.Factory.StartNew(delegate { return Run(roots, recurse, threads, exts, skipAny, skipTop, min, markers, ct); }, ct, TaskCreationOptions.LongRunning, TaskScheduler.Default);
    }

    static HashSet<ulong> projExt;
    static string[] nameLike = new string[0];
    static string[] fileLike = new string[0];

    public static void SetNameLike(string[] v) { nameLike = v ?? new string[0]; }
    public static void SetFileLike(string[] v) { fileLike = v ?? new string[0]; }

    static ScanResult Run(string[] roots, bool[] recurse, int[] threads, string[] exts, string[] skipAny, string[] skipTop, long min, bool markers, CancellationToken ct) {
        HashSet<ulong> ext = new HashSet<ulong>();
        foreach (string e in exts) fixed (char* p = e) ext.Add(Pack(p, e.Length));
        HashSet<ulong> pe = new HashSet<ulong>();
        foreach (string e in new string[] { "sln", "csproj", "vcxproj", "uproject" }) fixed (char* p = e) pe.Add(Pack(p, e.Length));
        projExt = pe;
        HashSet<string> any = new HashSet<string>(skipAny, StringComparer.OrdinalIgnoreCase);
        HashSet<string> top = new HashSet<string>(skipTop, StringComparer.OrdinalIgnoreCase);
        ScanResult total = new ScanResult();
        Exception error = null;
        List<Thread> all = new List<Thread>();
        for (int r = 0; r < roots.Length; r++) {
            Pool pool = new Pool(); pool.Threads = threads[r]; pool.Pending = 1; pool.Recurse = recurse[r];
            pool.Work.Push(roots[r]); pool.Signal.Release();
            for (int i = 0; i < pool.Threads; i++) {
                Thread t = new Thread(delegate() {
                    ScanResult res = new ScanResult();
                    try { Worker(pool, ext, any, top, min, markers, res, ct); }
                    catch (OperationCanceledException) { }
                    catch (Exception ex) { error = ex; pool.Signal.Release(pool.Threads); }
                    lock (total) {
                        total.Files.AddRange(res.Files); total.Bytes += res.Bytes; total.Dirs += res.Dirs; total.Entries += res.Entries;
                        total.Pruned += res.Pruned; total.Links += res.Links; total.Denied += res.Denied; total.CloudOnly += res.CloudOnly; total.TooSmall += res.TooSmall; total.NameSkipped += res.NameSkipped;
                    }
                });
                t.IsBackground = true; t.Start(); all.Add(t);
            }
        }
        foreach (Thread t in all) t.Join();
        ct.ThrowIfCancellationRequested();
        if (error != null) throw error;
        total.Files.Sort(delegate(MediaFile a, MediaFile b) {
            int c = a.Length.CompareTo(b.Length);
            return c != 0 ? c : string.CompareOrdinal(a.Path, b.Path);
        });
        return total;
    }

    static void Worker(Pool pool, HashSet<ulong> ext, HashSet<string> any, HashSet<string> top, long min, bool markers, ScanResult res, CancellationToken ct) {
        List<string> subs = new List<string>();
        while (true) {
            pool.Signal.Wait(ct);
            string dir;
            if (!pool.Work.TryPop(out dir)) return;
            subs.Clear();
            ScanDir(dir, ext, any, top, min, markers, res, subs);
            if (pool.Recurse && subs.Count > 0) {
                Interlocked.Add(ref pool.Pending, subs.Count);
                pool.Work.PushRange(subs.ToArray());
                pool.Signal.Release(subs.Count);
            }
            if (Interlocked.Decrement(ref pool.Pending) == 0) pool.Signal.Release(pool.Threads);
        }
    }

    static void ScanDir(string dir, HashSet<ulong> ext, HashSet<string> any, HashSet<string> top, long min, bool markers, ScanResult res, List<string> subs) {
        Native.FindData d;
        IntPtr h = Native.FindFirstFileExW(Native.Long(dir) + "*", 1, &d, 0, IntPtr.Zero, 2);
        if (h == new IntPtr(-1)) { if (Marshal.GetLastWin32Error() != 2) res.Denied++; return; }
        res.Dirs++;
        bool isTop = dir.Length == 3;
        int firstFile = res.Files.Count; long bytesBefore = res.Bytes;
        try {
            do {
                char* n = d.Name; int len = 0, dot = -1;
                for (; n[len] != 0; len++) if (n[len] == '.') dot = len;
                if ((d.Attr & 0x10) != 0) {
                    if (n[0] == '.' && (len == 1 || (len == 2 && n[1] == '.'))) continue;
                    res.Entries++;
                    if ((d.Attr & 0x400) != 0 && (d.Tag & 0x20000000) != 0) { res.Links++; continue; }
                    string name = new string(n, 0, len);
                    if (markers && (name == ".git" || name == ".svn" || name == ".hg")) {
                        res.Files.RemoveRange(firstFile, res.Files.Count - firstFile); res.Bytes = bytesBefore;
                        subs.Clear(); res.Pruned++; return;
                    }
                    bool prune = any.Contains(name) || (isTop && top.Contains(name));
                    for (int li = 0; !prune && li < nameLike.Length; li++)
                        if (name.IndexOf(nameLike[li], StringComparison.OrdinalIgnoreCase) >= 0) prune = true;
                    if (prune) { res.Pruned++; continue; }
                    subs.Add(dir + name + "\\");
                    continue;
                }
                res.Entries++;
                ulong epack = dot < 0 ? 0 : Pack(n + dot + 1, len - dot - 1);
                if (markers) {
                    if (projExt.Contains(epack)) {
                        res.Files.RemoveRange(firstFile, res.Files.Count - firstFile); res.Bytes = bytesBefore;
                        subs.Clear(); res.Pruned++; return;
                    }
                    if (len == 12 || len == 10) {
                        string m = new string(n, 0, len);
                        if (m == "CACHEDIR.TAG" || m == "pyvenv.cfg") {
                            res.Files.RemoveRange(firstFile, res.Files.Count - firstFile); res.Bytes = bytesBefore;
                            subs.Clear(); res.Pruned++; return;
                        }
                    }
                }
                if (dot < 0 || !ext.Contains(epack)) continue;
                if (fileLike.Length > 0) {
                    string fn = new string(n, 0, len); bool skip = false;
                    for (int li = 0; !skip && li < fileLike.Length; li++)
                        if (fn.IndexOf(fileLike[li], StringComparison.OrdinalIgnoreCase) >= 0) skip = true;
                    if (skip) { res.NameSkipped++; continue; }
                }
                if ((d.Attr & 0x400) != 0 && (d.Tag & 0x20000000) != 0) { res.Links++; continue; }
                if ((d.Attr & 0x441000) != 0) { res.CloudOnly++; continue; }
                long size = ((long)d.SizeHigh << 32) | d.SizeLow;
                if (size < min) { res.TooSmall++; continue; }
                MediaFile f = new MediaFile(); f.Path = dir + new string(n, 0, len); f.Length = size; f.Written = d.Written;
                res.Files.Add(f); res.Bytes += size;
            } while (Native.FindNextFileW(h, &d));
            if (Marshal.GetLastWin32Error() != 18) res.Denied++;
        } finally { Native.FindClose(h); }
    }

    public static Area[] Areas(List<MediaFile> files, string[] roots, int take) {
        Dictionary<string, Area> map = new Dictionary<string, Area>(StringComparer.OrdinalIgnoreCase);
        foreach (MediaFile f in files) {
            int end = 0;
            foreach (string r in roots) if (f.Path.StartsWith(r, StringComparison.OrdinalIgnoreCase)) { end = r.Length; break; }
            for (int i = 0; i < 2; i++) { int k = f.Path.IndexOf('\\', end); if (k < 0) break; end = k + 1; }
            string key = f.Path.Substring(0, end);
            Area a; if (!map.TryGetValue(key, out a)) { a = new Area(); a.Path = key; map[key] = a; }
            a.Bytes += f.Length; a.Count++;
        }
        return map.Values.OrderByDescending(delegate(Area a) { return a.Bytes; }).Take(take).ToArray();
    }
}

sealed class Governor {
    const double Floor = 128 * 1024;
    readonly object gate = new object(); readonly Stopwatch clock = Stopwatch.StartNew();
    readonly double cap; double rate; double next;
    long bytes;
    public Governor(double cap) { this.cap = cap; rate = cap; }

    public Task Take(int n) {
        double wait;
        lock (gate) {
            bytes += n;
            if (rate <= 0) return Task.FromResult(0);
            double now = clock.Elapsed.TotalSeconds;
            next = Math.Max(next, now - 0.05) + n / rate;
            wait = next - now;
        }
        return wait > 0.01 ? Task.Delay((int)(wait * 1000)) : Task.FromResult(0);
    }

    static async Task<double> Probe(IPAddress ip, int port) {
        Stopwatch sw = Stopwatch.StartNew();
        using (TcpClient c = new TcpClient(ip.AddressFamily)) {
            Task t = c.ConnectAsync(ip, port);
            Task ignore = t.ContinueWith(delegate(Task x) { Exception e = x.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
            if (await Task.WhenAny(t, Task.Delay(1500)).ConfigureAwait(false) != t || t.IsFaulted) return 1500;
            return sw.Elapsed.TotalMilliseconds;
        }
    }

    public async Task Adapt(Uri ep, CancellationToken ct) {
        IPAddress ip = null; double bestRtt = 1500;
        try {
            foreach (IPAddress a in await Dns.GetHostAddressesAsync(ep.DnsSafeHost).ConfigureAwait(false)) {
                double r = Math.Min(await Probe(a, ep.Port).ConfigureAwait(false), await Probe(a, ep.Port).ConfigureAwait(false));
                if (r < bestRtt) { bestRtt = r; ip = a; }
                if (ip != null) break;
            }
        } catch (SocketException) { }
        if (ip == null) return;
        lock (gate) { rate = Lim(4 * 1024 * 1024); next = 0; bytes = 0; }
        Queue<double> window = new Queue<double>(); window.Enqueue(bestRtt);
        bool ramp = true; double prev = clock.Elapsed.TotalSeconds;
        while (!ct.IsCancellationRequested) {
            await Task.Delay(700).ConfigureAwait(false);
            double rtt = Math.Min(await Probe(ip, ep.Port).ConfigureAwait(false), await Probe(ip, ep.Port).ConfigureAwait(false));
            window.Enqueue(rtt); if (window.Count > 200) window.Dequeue();
            double delay = rtt - window.Min();
            lock (gate) {
                double now = clock.Elapsed.TotalSeconds, actual = bytes / (now - prev);
                prev = now; bytes = 0;
                if (delay > 40) { ramp = false; rate = Math.Max(Floor, Math.Min(rate, Math.Max(actual, Floor)) * 0.75); next = Math.Min(next, now + 1); }
                else if (actual > rate * 0.7) rate = Lim(rate * (ramp ? 2 : 1.08));
            }
        }
    }
    double Lim(double r) { return cap > 0 ? Math.Min(r, cap) : r; }
}

public sealed class CodeException : Exception {
    public readonly int Status; public readonly bool Local;
    public CodeException(int status, bool local) : base(status.ToString(CultureInfo.InvariantCulture)) { Status = status; Local = local; }

    public static int Of(Exception e) {
        int code = 500;
        for (; e != null; e = e.InnerException) {
            CodeException c = e as CodeException;
            if (c != null) return c.Status;
            if (e is OperationCanceledException) code = 499;
            else if (e is HttpRequestException || e is WebException || e is SocketException || e is IOException) code = 502;
        }
        return code;
    }
}

public sealed class Failure { public int Code; public string Path; public string Detail; }

sealed class FileSlice : HttpContent {
    const int Chunk = 64 * 1024;
    static readonly ConcurrentBag<byte[]> Buffers = new ConcurrentBag<byte[]>();
    readonly FileStream file; readonly long length; readonly Uploader up; readonly CancellationTokenSource stall;
    public long Counted; public string Md5;
    public FileSlice(FileStream file, long length, Uploader up, CancellationTokenSource stall) { this.file = file; this.length = length; this.up = up; this.stall = stall; }
    protected override bool TryComputeLength(out long n) { n = length; return true; }
    protected override async Task SerializeToStreamAsync(Stream s, TransportContext c) {
        byte[] buf; if (!Buffers.TryTake(out buf)) buf = new byte[Chunk];
        MD5 md5 = Uploader.NewMd5();
        try {
            long left = length;
            while (left > 0) {
                int n = await file.ReadAsync(buf, 0, (int)Math.Min(Chunk, left)).ConfigureAwait(false);
                if (n == 0) throw new CodeException(409, true);
                if (md5 != null) md5.TransformBlock(buf, 0, n, null, 0);
                Task t = up.Gov.Take(n);
                if (!t.IsCompleted) { stall.CancelAfter(Timeout.Infinite); await t.ConfigureAwait(false); }
                stall.CancelAfter(Uploader.StallMs);
                stall.Token.ThrowIfCancellationRequested();
                await s.WriteAsync(buf, 0, n).ConfigureAwait(false);
                left -= n; Counted += n; Interlocked.Add(ref up.SentBytes, n);
            }
            if (md5 != null) { md5.TransformFinalBlock(buf, 0, 0); Md5 = Uploader.Hex(md5.Hash); }
        } finally { if (md5 != null) md5.Dispose(); Buffers.Add(buf); }
    }
}

public sealed class Uploader {
    internal const int StallMs = 90000;
    const long MB = 1024 * 1024, MultipartFrom = 64 * MB, SmallMax = 1 * MB;
    const int Attempts = 6;

    readonly Uri endpoint; readonly string bucket, keyId, secret, prefix; readonly int concurrency;
    readonly HttpClient http; readonly CancellationTokenSource stop;
    readonly ConcurrentDictionary<string, Remote> remote = new ConcurrentDictionary<string, Remote>(StringComparer.Ordinal);
    readonly ConcurrentDictionary<Multi, bool> active = new ConcurrentDictionary<Multi, bool>();
    readonly object signGate = new object(); string signDay; byte[] signKey;
    Task running; volatile Exception fatal;
    internal Governor Gov = new Governor(0); internal long SentBytes;
    int done; long doneBytes;

    public ConcurrentQueue<Failure> Failures = new ConcurrentQueue<Failure>();
    public long PlannedBytes, Skipped; public int PlannedFiles;
    public long Sent { get { return Interlocked.Read(ref SentBytes); } }
    public int Done { get { return done; } }
    public long DoneBytes { get { return Interlocked.Read(ref doneBytes); } }

    struct Remote { public long Size; public DateTime Modified; }
    sealed class Item { public MediaFile File; public string Key; }
    sealed class Multi {
        public Item Item; public string Id; public string[] Tags; public int Left; public volatile bool Failed;
        public long PartSize; public Task Create; public readonly object Gate = new object();
    }

    public Uploader(string endpoint, string bucket, string keyId, string secret, string prefix, int concurrency, CancellationToken ct) {
        this.endpoint = new Uri(endpoint.TrimEnd('/')); this.bucket = bucket; this.keyId = keyId.Trim(); this.secret = secret.Trim();
        this.prefix = prefix.Replace('\\', '/').Trim('/'); this.concurrency = concurrency;
        stop = CancellationTokenSource.CreateLinkedTokenSource(ct);
        if (ServicePointManager.SecurityProtocol != 0) ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
        ServicePoint sp = ServicePointManager.FindServicePoint(this.endpoint);
        sp.ConnectionLimit = concurrency + 4; sp.Expect100Continue = false; sp.UseNagleAlgorithm = false;
        HttpClientHandler h = new HttpClientHandler(); h.AllowAutoRedirect = false; h.UseCookies = false;
        if (this.endpoint.IsLoopback) h.UseProxy = false;
        try { h.MaxConnectionsPerServer = concurrency + 4; } catch (PlatformNotSupportedException) { }
        http = new HttpClient(h); http.Timeout = Timeout.InfiniteTimeSpan; http.DefaultRequestHeaders.ExpectContinue = false;
    }

    internal static string Hex(byte[] b) { StringBuilder s = new StringBuilder(b.Length * 2); foreach (byte x in b) s.Append(x.ToString("x2")); return s.ToString(); }
    static byte[] Hmac(byte[] k, string s) { using (HMACSHA256 h = new HMACSHA256(k)) return h.ComputeHash(Encoding.UTF8.GetBytes(s)); }
    static bool noMd5;
    internal static MD5 NewMd5() {
        if (noMd5) return null;
        try { return MD5.Create(); } catch (Exception) { noMd5 = true; return null; }
    }
    static string Enc(string s) {
        StringBuilder b = new StringBuilder(s.Length + 16);
        foreach (byte c in new UTF8Encoding(false, true).GetBytes(s)) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~') b.Append((char)c);
            else b.Append('%').Append(c.ToString("X2"));
        }
        return b.ToString();
    }

    HttpRequestMessage Sign(string method, string key, string query, string mtime) {
        string path = "/" + Enc(bucket) + (key == null ? "" : "/" + string.Join("/", key.Split('/').Select(new Func<string, string>(Enc))));
        Uri uri = new Uri(endpoint.GetLeftPart(UriPartial.Authority) + path + (query.Length > 0 ? "?" + query : ""));
        DateTime now = DateTime.UtcNow;
        string stamp = now.ToString("yyyyMMdd'T'HHmmss'Z'", CultureInfo.InvariantCulture), day = stamp.Substring(0, 8), scope = day + "/auto/s3/aws4_request";
        string signed = "host;x-amz-content-sha256;x-amz-date" + (mtime != null ? ";x-amz-meta-mtime" : "");
        string canon = method + "\n" + path + "\n" + query + "\nhost:" + uri.Authority + "\nx-amz-content-sha256:UNSIGNED-PAYLOAD\nx-amz-date:" + stamp + "\n"
            + (mtime != null ? "x-amz-meta-mtime:" + mtime + "\n" : "") + "\n" + signed + "\nUNSIGNED-PAYLOAD";
        byte[] k;
        lock (signGate) {
            if (signDay != day) { signKey = Hmac(Hmac(Hmac(Hmac(Encoding.UTF8.GetBytes("AWS4" + secret), day), "auto"), "s3"), "aws4_request"); signDay = day; }
            k = signKey;
        }
        string hash; using (SHA256 sha = SHA256.Create()) hash = Hex(sha.ComputeHash(Encoding.UTF8.GetBytes(canon)));
        string sig = Hex(Hmac(k, "AWS4-HMAC-SHA256\n" + stamp + "\n" + scope + "\n" + hash));
        HttpRequestMessage m = new HttpRequestMessage(new HttpMethod(method), uri);
        m.Version = HttpVersion.Version11;
        m.Headers.TryAddWithoutValidation("x-amz-content-sha256", "UNSIGNED-PAYLOAD");
        m.Headers.TryAddWithoutValidation("x-amz-date", stamp);
        if (mtime != null) m.Headers.TryAddWithoutValidation("x-amz-meta-mtime", mtime);
        m.Headers.TryAddWithoutValidation("Authorization", "AWS4-HMAC-SHA256 Credential=" + keyId + "/" + scope + ", SignedHeaders=" + signed + ", Signature=" + sig);
        return m;
    }

    sealed class Reply { public string Body, ETag; }

    async Task<Reply> Once(string method, string key, string query, HttpContent content, string type, string mtime, CancellationTokenSource cts) {
        using (HttpRequestMessage m = Sign(method, key, query, mtime)) {
            if (content != null) { m.Content = content; if (type != null) content.Headers.ContentType = new MediaTypeHeaderValue(type); }
            using (HttpResponseMessage r = await http.SendAsync(m, HttpCompletionOption.ResponseContentRead, cts.Token).ConfigureAwait(false)) {
                string body = r.Content == null ? "" : await r.Content.ReadAsStringAsync().ConfigureAwait(false);
                if (!r.IsSuccessStatusCode) throw new CodeException((int)r.StatusCode, false);
                Reply p = new Reply(); p.Body = body;
                IEnumerable<string> v; if (r.Headers.TryGetValues("ETag", out v)) p.ETag = v.First().Trim('"');
                return p;
            }
        }
    }

    async Task<T> Retry<T>(Func<CancellationTokenSource, Task<T>> action, CancellationToken ct) {
        for (int i = 1; ; i++) {
            Exception err;
            using (CancellationTokenSource cts = CancellationTokenSource.CreateLinkedTokenSource(ct)) {
                cts.CancelAfter(StallMs);
                try { return await action(cts).ConfigureAwait(false); }
                catch (Exception e) { err = e; }
            }
            ct.ThrowIfCancellationRequested();
            CodeException c = err as CodeException;
            int code = err is OperationCanceledException ? 504 : CodeException.Of(err);
            bool local = c != null && c.Local;
            if (!local && (code == 401 || code == 403)) { fatal = err; stop.Cancel(); }
            bool again = code == 408 || code == 422 || code == 429 || (code >= 500 && !local && (c != null || code > 500));
            if (!again || i == Attempts) throw new CodeException(code, local);
            int jitter = Math.Abs(Guid.NewGuid().GetHashCode() % 250);
            await Task.Delay((250 << i) + jitter, ct).ConfigureAwait(false);
        }
    }
    Task<Reply> Call(string method, string key, string query, string body, string type, string mtime, CancellationToken ct) {
        return Retry(delegate(CancellationTokenSource cts) {
            HttpContent c = body == null ? null : new ByteArrayContent(Encoding.UTF8.GetBytes(body));
            return Once(method, key, query, c, type, mtime, cts);
        }, ct);
    }

    static string Norm(string k) { return k.Normalize(NormalizationForm.FormC); }
    public Task StartListing() { return Task.Run(new Func<Task>(List)); }
    async Task List() {
        string token = null; string p = prefix.Length > 0 ? prefix + "/" : "";
        do {
            string q = (token != null ? "continuation-token=" + Enc(token) + "&" : "") + "list-type=2&prefix=" + Enc(p);
            XElement x = XDocument.Parse((await Call("GET", null, q, null, null, null, stop.Token).ConfigureAwait(false)).Body).Root;
            XNamespace ns = x.Name.Namespace;
            foreach (XElement c in x.Elements(ns + "Contents")) {
                Remote r; r.Size = (long)c.Element(ns + "Size");
                r.Modified = DateTime.Parse((string)c.Element(ns + "LastModified"), CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal);
                remote[Norm((string)c.Element(ns + "Key"))] = r;
            }
            token = (string)x.Element(ns + "NextContinuationToken");
        } while (!string.IsNullOrEmpty(token));
    }

    void Fail(MediaFile f, Exception e) {
        Failure x = new Failure(); x.Code = CodeException.Of(e); x.Path = f.Path;
        for (Exception c = e; c != null; c = c.InnerException) x.Detail = (x.Detail == null ? "" : x.Detail + " <- ") + c.GetType().Name + ": " + c.Message;
        Failures.Enqueue(x);
    }

    public Task Start(List<MediaFile> files, bool polite, double maxBytesPerSec, int limit) { return Start(files, polite, maxBytesPerSec, limit, null); }

    public Task Start(List<MediaFile> files, bool polite, double maxBytesPerSec, int limit, string singleKey) {
        List<Item> small = new List<Item>(), large = new List<Item>();
        HashSet<string> seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (MediaFile f in files) {
            if (limit > 0 && PlannedFiles >= limit) break;
            try {
                string path = f.Path.StartsWith(@"\\") ? "UNC/" + f.Path.Substring(2) : f.Path.Substring(0, 1).ToUpperInvariant() + f.Path.Substring(2);
                Item it = new Item(); it.File = f;
                it.Key = singleKey != null ? singleKey : (prefix.Length > 0 ? prefix + "/" : "") + path.Replace('\\', '/');
                string norm = Norm(it.Key);
                if (new UTF8Encoding(false, true).GetByteCount(it.Key) > 1024) throw new CodeException(414, true);
                if (!seen.Add(norm)) throw new CodeException(409, true);
                Remote r;
                if (remote.TryGetValue(norm, out r) && r.Size == f.Length && r.Modified >= f.ModifiedUtc.AddSeconds(-1)) { Skipped++; continue; }
                (f.Length <= SmallMax ? small : large).Add(it);
                PlannedBytes += f.Length; PlannedFiles++;
            } catch (Exception e) { Fail(f, e); }
        }
        Gov = new Governor(maxBytesPerSec);
        running = Task.Run(async delegate {
            using (CancellationTokenSource end = new CancellationTokenSource()) {
                Task adapt = polite ? Gov.Adapt(endpoint, end.Token) : Task.FromResult(0);
                try {
                    await Pump(small.Select(delegate(Item i) { return new Func<Task>(delegate { return Single(i); }); }), concurrency).ConfigureAwait(false);
                    await Pump(LargeJobs(large), Math.Min(concurrency, 12)).ConfigureAwait(false);
                } finally { end.Cancel(); }
                await adapt.ConfigureAwait(false);
            }
            if (fatal != null) throw fatal;
            stop.Token.ThrowIfCancellationRequested();
        });
        return running;
    }

    async Task Pump(IEnumerable<Func<Task>> jobs, int workers) {
        using (IEnumerator<Func<Task>> e = jobs.GetEnumerator()) {
            Func<Task> loop = async delegate {
                while (!stop.IsCancellationRequested) {
                    Func<Task> job;
                    lock (e) { if (!e.MoveNext()) return; job = e.Current; }
                    await job().ConfigureAwait(false);
                }
            };
            await Task.WhenAll(Enumerable.Range(0, workers).Select(delegate(int i) { return Task.Run(loop); })).ConfigureAwait(false);
        }
    }

    IEnumerable<Func<Task>> LargeJobs(List<Item> items) {
        foreach (Item it in items) {
            Item item = it;
            if (item.File.Length < MultipartFrom) { yield return delegate { return Single(item); }; continue; }
            Multi m = new Multi(); m.Item = item;
            m.PartSize = Math.Max(16 * MB, (item.File.Length / 10000 / MB + 1) * MB);
            int count = (int)((item.File.Length + m.PartSize - 1) / m.PartSize);
            m.Tags = new string[count]; m.Left = count;
            for (int i = 0; i < count; i++) { int part = i; yield return delegate { return Part(m, part); }; }
        }
    }

    static void CheckSame(FileStream fs, MediaFile f) {
        if (fs.Length != f.Length || Native.WriteTime(fs) != f.Written) throw new CodeException(409, true);
    }
    static string Mtime(MediaFile f) {
        return ((f.Written - 116444736000000000L) / 1e7).ToString("0.#######", CultureInfo.InvariantCulture);
    }

    Task<string> Send(MediaFile f, string key, string query, long offset, long length, string type, string mtime) {
        return Retry(async delegate(CancellationTokenSource cts) {
            using (FileStream fs = Native.OpenRead(f.Path)) {
                CheckSame(fs, f);
                fs.Position = offset;
                FileSlice body = new FileSlice(fs, length, this, cts); bool ok = false;
                try {
                    Reply r = await Once("PUT", key, query, body, type, mtime, cts).ConfigureAwait(false);
                    CheckSame(fs, f);
                    if (body.Md5 != null && !string.Equals(r.ETag, body.Md5, StringComparison.OrdinalIgnoreCase)) throw new CodeException(422, true);
                    ok = true; return r.ETag;
                } finally { if (!ok) Interlocked.Add(ref SentBytes, -body.Counted); }
            }
        }, stop.Token);
    }

    void Finished(MediaFile f) { Interlocked.Increment(ref done); Interlocked.Add(ref doneBytes, f.Length); }

    async Task Single(Item it) {
        try { await Send(it.File, it.Key, "", 0, it.File.Length, Mime(it.File.Path), Mtime(it.File)).ConfigureAwait(false); Finished(it.File); }
        catch (Exception e) { if (!stop.IsCancellationRequested) Fail(it.File, e); }
    }

    async Task Begin(Multi m) {
        Reply r = await Call("POST", m.Item.Key, "uploads=", "", Mime(m.Item.File.Path), Mtime(m.Item.File), stop.Token).ConfigureAwait(false);
        XElement x = XDocument.Parse(r.Body).Root;
        m.Id = (string)x.Element(x.Name.Namespace + "UploadId");
        active[m] = true;
    }

    async Task Part(Multi m, int i) {
        MediaFile f = m.Item.File;
        if (!m.Failed) {
            try {
                Task create; lock (m.Gate) { if (m.Create == null) m.Create = Begin(m); create = m.Create; }
                await create.ConfigureAwait(false);
                long off = i * m.PartSize;
                m.Tags[i] = await Send(f, m.Item.Key, "partNumber=" + (i + 1) + "&uploadId=" + Enc(m.Id), off, Math.Min(m.PartSize, f.Length - off), null, null).ConfigureAwait(false);
            } catch (Exception e) {
                bool first; lock (m.Gate) { first = !m.Failed; m.Failed = true; }
                if (first && !stop.IsCancellationRequested) Fail(f, e);
            }
        }
        if (Interlocked.Decrement(ref m.Left) != 0) return;
        if (m.Failed) { await Abort(m).ConfigureAwait(false); return; }
        try { await Complete(m).ConfigureAwait(false); bool x; active.TryRemove(m, out x); Finished(f); return; }
        catch (Exception e) { if (!stop.IsCancellationRequested) Fail(f, e); }
        await Abort(m).ConfigureAwait(false);
    }

    async Task Complete(Multi m) {
        StringBuilder b = new StringBuilder("<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">");
        for (int i = 0; i < m.Tags.Length; i++) b.Append("<Part><PartNumber>").Append(i + 1).Append("</PartNumber><ETag>\"").Append(m.Tags[i]).Append("\"</ETag></Part>");
        string xml = b.Append("</CompleteMultipartUpload>").ToString(), query = "uploadId=" + Enc(m.Id);
        CodeException gone = null;
        try {
            await Retry(async delegate(CancellationTokenSource cts) {
                Reply r = await Once("POST", m.Item.Key, query, new ByteArrayContent(Encoding.UTF8.GetBytes(xml)), "application/xml", null, cts).ConfigureAwait(false);
                if (XDocument.Parse(r.Body).Root.Name.LocalName == "Error") throw new CodeException(502, false);
                return r;
            }, stop.Token).ConfigureAwait(false);
        } catch (CodeException e) { if (e.Status != 404) throw; gone = e; }
        if (gone == null) return;
        string want = null;
        using (MD5 md5 = NewMd5()) if (md5 != null) want = Hex(md5.ComputeHash(m.Tags.SelectMany(new Func<string, IEnumerable<byte>>(Unhex)).ToArray())) + "-" + m.Tags.Length;
        Reply head = await Call("HEAD", m.Item.Key, "", null, null, null, stop.Token).ConfigureAwait(false);
        if (want == null || head.ETag != want) throw gone;
    }
    static IEnumerable<byte> Unhex(string s) { for (int i = 0; i + 1 < s.Length; i += 2) yield return Convert.ToByte(s.Substring(i, 2), 16); }

    async Task Abort(Multi m) {
        bool x; if (!active.TryRemove(m, out x)) return;
        using (CancellationTokenSource t = new CancellationTokenSource(10000)) {
            try { await Once("DELETE", m.Item.Key, "uploadId=" + Enc(m.Id), null, null, null, t).ConfigureAwait(false); }
            catch (Exception) { }
        }
    }

    public void Shutdown() {
        stop.Cancel();
        try { if (running != null) running.Wait(15000); } catch (AggregateException) { }
        Task.WaitAll(active.Keys.Select(delegate(Multi m) { return Task.Run(delegate { return Abort(m); }); }).ToArray(), 15000);
        http.Dispose();
    }

    static string Mime(string path) {
        string e = path.Substring(path.LastIndexOf('.') + 1).ToLowerInvariant();
        switch (e) {
            case "jpg": case "jpeg": return "image/jpeg";
            case "png": case "heic": case "heif": return "image/" + e;
            case "mp4": case "m4v": return "video/mp4";
            case "mov": return "video/quicktime";
            case "3gp": return "video/3gpp";
            case "avi": return "video/x-msvideo";
            case "mts": case "m2ts": return "video/mp2t";
            default: return "application/octet-stream";
        }
    }
}
}
'@

if (-not ('MediaR2.Uploader' -as [type])) {
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        Add-Type -TypeDefinition $source -CompilerOptions '/unsafe', '/optimize+' -IgnoreWarnings -WarningAction SilentlyContinue
    } else {
        Add-Type -AssemblyName System.Net.Http
        $cp = New-Object System.CodeDom.Compiler.CompilerParameters
        $cp.GenerateInMemory = $true
        $cp.CompilerOptions = '/unsafe /optimize+'
        $cp.ReferencedAssemblies.AddRange([string[]]('System.dll', 'System.Core.dll', 'System.Xml.dll', 'System.Xml.Linq.dll', [Net.Http.HttpClient].Assembly.Location))
        Add-Type -TypeDefinition $source -CompilerParameters $cp
    }
}

function Stop-With([int]$code) { throw (New-Object MediaR2.CodeException($code, $true)) }

function Get-UploadState($up, $ms) {
    [ordered]@{
        planned = $up.PlannedFiles; plannedBytes = $up.PlannedBytes
        uploaded = $up.Done; uploadedBytes = $up.DoneBytes; sentBytes = $up.Sent
        skipped = $up.Skipped; failed = $up.Failures.Count; ms = $ms
    }
}

$kinds = @{
    Image = 'jpg jpeg png heic heif dng cr2 cr3 nef arw raf orf rw2'
    Video = 'mp4 mov m4v 3gp avi mts m2ts'
}

$response = [ordered]@{ code = 200 }
$up = $null
$zipPath = $null
$uploadClock = New-Object Diagnostics.Stopwatch
$proc = [Diagnostics.Process]::GetCurrentProcess()
$oldPriority = $proc.PriorityClass
$cancel = New-Object Threading.CancellationTokenSource
try {
    if ($MinSizeKB -lt 0 -or $Concurrency -lt 0 -or $Concurrency -gt 256 -or $MaxMbps -lt 0 -or $Limit -lt 0) { Stop-With 400 }
    $exts = foreach ($t in $Type.Split(',')) {
        if (-not $kinds.ContainsKey($t.Trim())) { Stop-With 400 }
        $kinds[$t.Trim()].Split(' ')
    }

    $skipAny = @()
    $skipTop = @()
    if (-not $NoPrune) {
        $skipAny = 'node_modules .git .svn .hg __pycache__ site-packages .venv .tox .nuget .cargo .rustup .gradle .m2 .npm .pnpm-store .cache .vscode .cursor .gemini .codex .claude .continue .aider .ollama AppData $RECYCLE.BIN bin obj build dist out target vendor packages bower_components .next .nuxt .terraform Intermediate Saved DerivedDataCache'.Split(' ') + @('System Volume Information', 'Zalo Data', 'Zalo')
        $skipTop = 'Windows', 'Windows.old', 'Program Files', 'Program Files (x86)', 'ProgramData', 'Recovery', 'WindowsApps', 'WpSystem', '$WinREAgent', 'SteamLibrary', 'XboxGames', 'Epic Games', 'GOG Games', 'Riot Games', 'EA Games', 'Origin Games', 'Games', 'MSOCache'
    }
    $skipAny += $Exclude
    [MediaR2.Scanner]::SetNameLike([string[]]@($ExcludeLike | Where-Object { $_ }))
    [MediaR2.Scanner]::SetFileLike([string[]]@($ExcludeFileLike | Where-Object { $_ }))

    if ($Path -or $KnownFolders -or $TopPath) {
        $roots = @()
        if ($KnownFolders) {
            $dl = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders' -ErrorAction SilentlyContinue).'{374DE290-123F-4565-9164-39C4925E467B}'
            if (-not $dl) { $dl = Join-Path $HOME 'Downloads' }
            $roots += @($dl, [Environment]::GetFolderPath('MyPictures'), [Environment]::GetFolderPath('MyVideos')) |
                Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) }
            $sys = [IO.Path]::GetPathRoot([Environment]::SystemDirectory)
            $roots += @([IO.DriveInfo]::GetDrives() | Where-Object {
                $_.IsReady -and $_.Name -ne $sys -and ($_.DriveType -eq 'Fixed' -or ($IncludeRemovable -and $_.DriveType -eq 'Removable'))
            } | ForEach-Object { $_.Name })
        }
        $roots += foreach ($p in $Path) {
            if (-not (Test-Path -LiteralPath $p -PathType Container)) { Stop-With 404 }
            (Resolve-Path -LiteralPath $p).ProviderPath
        }
        if (-not $roots -and -not $TopPath) { Stop-With 404 }
    } else {
        $sys = [IO.Path]::GetPathRoot([Environment]::SystemDirectory)
        $roots = @($HOME) + @([IO.DriveInfo]::GetDrives() | Where-Object {
            $_.IsReady -and $_.Name -ne $sys -and ($_.DriveType -eq 'Fixed' -or ($IncludeRemovable -and $_.DriveType -eq 'Removable'))
        } | ForEach-Object { $_.Name })
    }
    $norm = @($roots | ForEach-Object { $_.TrimEnd('\') + '\' } | Sort-Object -Unique)
    $roots = @($norm | Where-Object { $r = $_; -not ($norm | Where-Object { $_ -ne $r -and $r.StartsWith($_, 'OrdinalIgnoreCase') }) })

    $topRoots = @()
    if ($TopPath) {
        $topList = foreach ($p in $TopPath) {
            if (-not (Test-Path -LiteralPath $p -PathType Container)) { Stop-With 404 }
            (Resolve-Path -LiteralPath $p).ProviderPath.TrimEnd('\') + '\'
        }
        $topNorm = @($topList | Sort-Object -Unique)
        $topRoots = @($topNorm | Where-Object { $t = $_; -not ($roots | Where-Object { $t.StartsWith($_, 'OrdinalIgnoreCase') }) })
    }
    $recurse = @($roots | ForEach-Object { $true }) + @($topRoots | ForEach-Object { $false })
    $roots = @($roots) + @($topRoots)
    if (-not $roots) { Stop-With 404 }

    if ($Upload) {
        if (-not $env:R2_ACCESS_KEY_ID -or -not $env:R2_SECRET_ACCESS_KEY) { Stop-With 401 }
        if (-not $env:R2_BUCKET -or (-not $env:R2_ENDPOINT -and -not $env:R2_ACCOUNT_ID)) { Stop-With 400 }
        $endpoint = if ($env:R2_ENDPOINT) { $env:R2_ENDPOINT } else { "https://$($env:R2_ACCOUNT_ID).r2.cloudflarestorage.com" }
        $uri = $endpoint -as [Uri]
        if (-not $uri -or -not $uri.IsAbsoluteUri -or ($uri.Scheme -ne 'https' -and -not ($uri.Scheme -eq 'http' -and $uri.IsLoopback))) { Stop-With 400 }
        if (-not $AllowMetered -and [MediaR2.Native]::IsMetered()) { Stop-With 412 }
    }

    $proc.PriorityClass = 'BelowNormal'
    $cores = [Environment]::ProcessorCount
    $anyHdd = $false
    $threads = foreach ($r in $roots) {
        if ([MediaR2.Native]::IsHdd($r)) { $anyHdd = $true; 2 } else { [Math]::Max(2, [Math]::Min(16, [int]($cores / 2))) }
    }
    if ($Concurrency -eq 0) {
        $Concurrency = [Math]::Max(8, [Math]::Min(48, $cores * 3))
        if ($anyHdd -or [MediaR2.Native]::FreeRamMB() -lt 2048) { $Concurrency = [Math]::Min($Concurrency, 16) }
    }

    if ($Upload) {
        $up = New-Object MediaR2.Uploader($endpoint, $env:R2_BUCKET, $env:R2_ACCESS_KEY_ID, $env:R2_SECRET_ACCESS_KEY, $Prefix, $Concurrency, $cancel.Token)
        $listing = $up.StartListing()
    }

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $scanTask = [MediaR2.Scanner]::Start([string[]]$roots, [bool[]]$recurse, [int[]]$threads, [string[]]$exts, [string[]]$skipAny, [string[]]$skipTop, [long]$MinSizeKB * 1024, (-not $NoPrune), $cancel.Token)
    while (-not $scanTask.Wait(50)) { }
    $scan = $scanTask.Result
    $files = $scan.Files
    $response.scan = [ordered]@{
        files = $files.Count; bytes = $scan.Bytes; dirs = $scan.Dirs; entries = $scan.Entries
        pruned = $scan.Pruned; links = $scan.Links; denied = $scan.Denied; cloudOnly = $scan.CloudOnly; tooSmall = $scan.TooSmall; nameSkipped = $scan.NameSkipped
        ms = $clock.ElapsedMilliseconds
    }
    $response.areas = [object[]]@([MediaR2.Scanner]::Areas($files, [string[]]$roots, 20) | ForEach-Object {
        [ordered]@{ path = $_.Path; files = $_.Count; bytes = $_.Bytes }
    })
    if ($Report) {
        $files | Select-Object Path, Length, ModifiedUtc | Export-Csv -LiteralPath $Report -NoTypeInformation -Encoding UTF8
    }

    if ($Upload -and $Zip -and $files.Count) {
        $dir = if ($ZipDir) { $ZipDir } else { $env:TEMP }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { Stop-With 404 }
        $script:zipPath = Join-Path $dir $ZipName
        $need = ($files | Measure-Object -Property Length -Sum).Sum
        $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $dir).ProviderPath))).AvailableFreeSpace
        if ($free -lt $need + 64MB) { Stop-With 507 }
        $response.zip = [ordered]@{ path = $zipPath; files = $files.Count; bytes = $need }
        $zipClock = [Diagnostics.Stopwatch]::StartNew()
        Add-Type -AssemblyName System.IO.Compression
        $zipArchive = $null
        $fsz = [IO.File]::Open($zipPath, 'Create')
        try {
            $zipArchive = New-Object IO.Compression.ZipArchive($fsz, [IO.Compression.ZipArchiveMode]::Create)
            $zdone = 0L; $buf = New-Object 'byte[]' 1048576
            foreach ($mf in $files) {
                if ($cancel.IsCancellationRequested) { Stop-With 499 }
                $entryName = ($mf.Path -replace '^([A-Za-z]):', '$1' -replace '^\\\\', 'UNC/') -replace '\\', '/'
                $mtime = $mf.ModifiedUtc
                $entry = $zipArchive.CreateEntry($entryName, [IO.Compression.CompressionLevel]::NoCompression)
                if ($mtime.Year -ge 1980 -and $mtime.Year -le 2107) { $entry.LastWriteTime = [DateTimeOffset]$mtime }
                $es = $entry.Open()
                $src = [MediaR2.Native]::OpenRead($mf.Path)
                try { while (($n = $src.Read($buf, 0, $buf.Length)) -gt 0) { $es.Write($buf, 0, $n) } }
                finally { $src.Dispose(); $es.Dispose() }
                $zdone += $mf.Length
                if ($Progress) { Write-Response ([ordered]@{ code = 102; zip = [ordered]@{ done = $zdone; total = $need; files = $files.Count; ms = $zipClock.ElapsedMilliseconds } }) }
            }
        } finally { if ($zipArchive) { $zipArchive.Dispose() }; $fsz.Dispose() }
        $response.zip.ms = $zipClock.ElapsedMilliseconds

        $wt = (Get-Item -LiteralPath $zipPath).LastWriteTimeUtc.ToFileTimeUtc()
        $mfz = New-Object MediaR2.MediaFile
        $mfz.Path = $zipPath; $mfz.Length = (Get-Item -LiteralPath $zipPath).Length; $mfz.Written = $wt
        $one = New-Object 'System.Collections.Generic.List[MediaR2.MediaFile]'
        $one.Add($mfz)
        $key = (($(if ($Prefix) { $Prefix.Replace('\', '/').Trim('/') + '/' } else { '' })) + $ZipName)
        while (-not $listing.Wait(100)) { }
        $uploadClock.Start()
        $task = $up.Start($one, (-not $FullSpeed), $MaxMbps * 125000.0, 0, $key)
        while (-not $task.Wait(1000)) {
            if ($Progress) { Write-Response ([ordered]@{ code = 102; upload = Get-UploadState $up $uploadClock.ElapsedMilliseconds }) }
        }
        Remove-Item -LiteralPath $zipPath -ErrorAction SilentlyContinue
        if ($up.Failures.Count) { $response.code = 207 }
    } elseif ($Upload) {
        while (-not $listing.Wait(100)) { }
        $uploadClock.Start()
        $task = $up.Start($files, (-not $FullSpeed), $MaxMbps * 125000.0, $Limit)
        while (-not $task.Wait(1000)) {
            if ($Progress) { Write-Response ([ordered]@{ code = 102; upload = Get-UploadState $up $uploadClock.ElapsedMilliseconds }) }
        }
        if ($up.Failures.Count) { $response.code = 207 }
    }
} catch {
    $response.code = [MediaR2.CodeException]::Of($_.Exception)
    if ($Detail) {
        $e = $_.Exception
        $chain = while ($e) { "$($e.GetType().Name): $($e.Message)"; $e = $e.InnerException }
        $response.detail = $chain -join ' <- '
    }
} finally {
    $cancel.Cancel()
    if ($up) { $up.Shutdown() }
    if ($zipPath) { Remove-Item -LiteralPath $zipPath -ErrorAction SilentlyContinue }
    $proc.PriorityClass = $oldPriority
}

if ($up) {
    $response.upload = Get-UploadState $up $uploadClock.ElapsedMilliseconds
    $response.errors = [object[]]@($up.Failures.ToArray() | ForEach-Object { $(if ($Detail) { [ordered]@{ code = $_.Code; path = $_.Path; detail = $_.Detail } } else { [ordered]@{ code = $_.Code; path = $_.Path } }) })
}
Write-Response $response
exit $(if ($response.code -eq 200) { 0 } elseif ($response.code -eq 207) { 1 } else { 2 })
