using System;
using System.Diagnostics;
using System.IO;
using System.Net.Sockets;
using System.Threading;

static class Launcher
{
    const string Url = "http://localhost:8765/";

    static bool Answering()
    {
        try { using (var c = new TcpClient()) { return c.ConnectAsync("127.0.0.1", 8765).Wait(700) && c.Connected; } }
        catch { return false; }
    }

    static void RunTask(string name)
    {
        try
        {
            var p = new ProcessStartInfo("schtasks.exe", "/run /tn \"" + name + "\"");
            p.CreateNoWindow = true; p.UseShellExecute = false;
            Process.Start(p).WaitForExit(5000);
        }
        catch { }
    }

    [STAThread]
    static void Main()
    {
        // Start the background parts if they are not running, then wait for the page.
        if (!Answering())
        {
            RunTask("InternetFixDashboard");
            RunTask("WifiWatchdog");
            for (int i = 0; i < 20 && !Answering(); i++) Thread.Sleep(500);
        }

        // Open as its own window in Edge when Edge is there, otherwise in the default browser.
        string[] roots = {
            Environment.GetEnvironmentVariable("ProgramFiles(x86)"),
            Environment.GetEnvironmentVariable("ProgramFiles"),
            Environment.GetEnvironmentVariable("LocalAppData")
        };
        foreach (string root in roots)
        {
            if (string.IsNullOrEmpty(root)) continue;
            string edge = Path.Combine(root, @"Microsoft\Edge\Application\msedge.exe");
            if (File.Exists(edge))
            {
                Process.Start(edge, "--app=" + Url + "#app --window-size=960,800");
                return;
            }
        }
        Process.Start(Url);
    }
}