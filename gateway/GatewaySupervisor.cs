using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

internal static class GatewaySupervisor
{
    private static readonly object LogLock = new object();
    private static readonly string DirectoryPath = AppDomain.CurrentDomain.BaseDirectory;
    private static readonly string LogPath = Path.Combine(DirectoryPath, "gateway.log");

    private static void Log(string message)
    {
        if (String.IsNullOrWhiteSpace(message)) return;
        lock (LogLock)
        {
            try
            {
                if (File.Exists(LogPath) && new FileInfo(LogPath).Length > 2 * 1024 * 1024)
                {
                    string previous = LogPath + ".previous";
                    File.Delete(previous);
                    File.Move(LogPath, previous);
                }
                File.AppendAllText(LogPath, "[" + DateTimeOffset.Now.ToString("o") + "] " + message + Environment.NewLine, Encoding.UTF8);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }

    private static int Main(string[] args)
    {
        if (args.Length != 1 || !File.Exists(args[0])) return 2;
        var start = new ProcessStartInfo(args[0], "\"" + Path.Combine(DirectoryPath, "gateway.mjs") + "\"");
        start.WorkingDirectory = DirectoryPath;
        start.UseShellExecute = false;
        start.CreateNoWindow = true;
        start.RedirectStandardOutput = true;
        start.RedirectStandardError = true;
        using (var proxy = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Internet Settings"))
        {
            if (proxy != null && Convert.ToInt32(proxy.GetValue("ProxyEnable", 0)) != 0)
            {
                var address = Convert.ToString(proxy.GetValue("ProxyServer", ""));
                var match = Regex.Match(address, @"^(?:https?://)?((?:127\.0\.0\.1|localhost):[0-9]{2,5})$");
                if (match.Success) start.EnvironmentVariables["CODEX_LOCAL_GATEWAY_HTTPS_PROXY"] = "http://" + match.Groups[1].Value;
            }
        }

        int delay = 1000;
        while (true)
        {
            var lifetime = Stopwatch.StartNew();
            try
            {
                using (var child = new Process { StartInfo = start })
                {
                    child.OutputDataReceived += (sender, e) => Log(e.Data);
                    child.ErrorDataReceived += (sender, e) => Log(e.Data);
                    if (!child.Start()) throw new InvalidOperationException("Could not start Node.");
                    Log("Gateway process PID " + child.Id + "; supervisor PID " + Process.GetCurrentProcess().Id + ".");
                    child.BeginOutputReadLine();
                    child.BeginErrorReadLine();
                    child.WaitForExit();
                    Log("Gateway process exited with code " + child.ExitCode + ".");
                }
            }
            catch (System.ComponentModel.Win32Exception e) { Log("Gateway launch error " + e.NativeErrorCode + "."); }
            catch (InvalidOperationException e) { Log(e.Message); }
            if (lifetime.Elapsed.TotalSeconds >= 30) delay = 1000;
            Thread.Sleep(delay);
            if (lifetime.Elapsed.TotalSeconds < 30) delay = Math.Min(delay * 2, 10000);
        }
    }
}
