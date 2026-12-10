using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;

[assembly: AssemblyVersion("3.0.2.3")]
[assembly: AssemblyFileVersion("3.0.2.3")]

// Stands in for nvidiaProfileInspector.exe: hands its arguments and folder to FakeInspector.ps1.
public static class FakeInspector
{
    public static int Main(string[] args)
    {
        string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
        ProcessStartInfo startInfo = new ProcessStartInfo(powershell);
        startInfo.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + Environment.GetEnvironmentVariable("FAKE_NPI_SCRIPT") + "\"";
        startInfo.UseShellExecute = false;
        startInfo.CreateNoWindow = true;
        startInfo.EnvironmentVariables["FAKE_NPI_ARGS"] = string.Join("\n", args);
        startInfo.EnvironmentVariables["FAKE_NPI_DIR"] = AppDomain.CurrentDomain.BaseDirectory;
        using (Process process = Process.Start(startInfo))
        {
            process.WaitForExit();
            return process.ExitCode;
        }
    }
}
