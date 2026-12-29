// NativeAOT C-ABI entry points for in-process Switch shader translation on iOS and macOS.
// Extends SwshXlate (dm/gfx/tools/dmsh_xlate/Program.cs) without modifying Program.cs.
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

static partial class SwshXlate
{
    static readonly object s_consoleLock = new();

    static unsafe int WriteUtf8(string text, byte* buf, nuint cap)
    {
        if (buf == null || cap == 0)
            return -1;

        if (string.IsNullOrEmpty(text))
        {
            buf[0] = 0;
            return 0;
        }

        byte[] bytes = Encoding.UTF8.GetBytes(text);
        nuint maxCopy = cap - 1;
        int truncated = 0;
        nuint copyLen = (nuint)bytes.Length;

        if (copyLen > maxCopy)
        {
            copyLen = maxCopy;
            truncated = 1;
            // Avoid splitting a multi-byte UTF-8 sequence.
            while (copyLen > 0 && (bytes[copyLen] & 0xC0) == 0x80)
                copyLen--;
        }

        if (copyLen > 0)
        {
            fixed (byte* src = bytes)
            {
                Buffer.MemoryCopy(src, buf, (long)maxCopy, (long)copyLen);
            }
        }

        buf[copyLen] = 0;
        return truncated;
    }

    [UnmanagedCallersOnly(EntryPoint = "nx18_xlate_source_sha")]
    public static unsafe int Nx18XlateSourceSha(byte* outBuf, nuint outCap)
    {
        try
        {
            if (outBuf == null || outCap == 0)
                return -1;
            int trunc = WriteUtf8(SourceSha ?? string.Empty, outBuf, outCap);
            return trunc == 0 ? 0 : -2;
        }
        catch
        {
            return -1;
        }
    }

    [UnmanagedCallersOnly(EntryPoint = "nx18_xlate_batch")]
    public static unsafe int Nx18XlateBatch(byte* jobJsonPath, byte* outDir, byte* errLogBuf, nuint errLogCap)
    {
        try
        {
            if (errLogBuf != null && errLogCap > 0)
                errLogBuf[0] = 0;

            if (jobJsonPath == null || outDir == null)
            {
                if (errLogBuf != null && errLogCap > 0)
                    WriteUtf8("[RED] nx18_xlate_batch: job_json_path and out_dir must be non-null\n", errLogBuf, errLogCap);
                return -1;
            }

            string jobPath = Marshal.PtrToStringUTF8((IntPtr)jobJsonPath);
            string outDirStr = Marshal.PtrToStringUTF8((IntPtr)outDir);

            if (string.IsNullOrEmpty(jobPath) || string.IsNullOrEmpty(outDirStr))
            {
                if (errLogBuf != null && errLogCap > 0)
                    WriteUtf8("[RED] nx18_xlate_batch: job_json_path and out_dir must be non-empty\n", errLogBuf, errLogCap);
                return -1;
            }

            int rc;
            string capturedErr;

            lock (s_consoleLock)
            {
                TextWriter prevOut = Console.Out;
                TextWriter prevErr = Console.Error;
                using var outWriter = new StringWriter();
                using var errWriter = new StringWriter();
                try
                {
                    Console.SetOut(outWriter);
                    Console.SetError(errWriter);
                    rc = Main(new[] { jobPath, outDirStr });
                }
                catch (Exception ex)
                {
                    errWriter.WriteLine($"[RED] nx18_xlate_batch: {ex.GetType().Name}: {ex.Message}");
                    rc = -1;
                }
                finally
                {
                    Console.SetOut(prevOut);
                    Console.SetError(prevErr);
                }

                capturedErr = errWriter.ToString();
            }

            if (errLogBuf != null && errLogCap > 0 && !string.IsNullOrEmpty(capturedErr))
                WriteUtf8(capturedErr, errLogBuf, errLogCap);

            return rc;
        }
        catch
        {
            return -1;
        }
    }
}
