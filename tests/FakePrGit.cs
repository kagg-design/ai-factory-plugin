using System;
using System.Diagnostics;

// Read the fixture's bare refs directly and use its preseeded tracking refs.
// Avoid Git for Windows spawning sh.exe for transport in restricted test hosts.
public static class FakePrGit
{
    public static int Main(string[] args)
    {
        foreach (string arg in args) if (arg == "fetch") return 0;
        string bareRemote = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_BARE_REMOTE") ?? "";
        if (bareRemote.Length > 0 && args.Length == 6 && args[0] == "-C" && args[2] == "ls-remote" &&
            args[3] == "--heads" && args[4] == "origin")
        {
            args = new[] { "-C", bareRemote, "show-ref", "--verify", args[5] };
        }
        string realGit = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_REAL_GIT") ?? "";
        if (realGit.Length == 0) return 2;
        var start = new ProcessStartInfo(realGit);
        string[] quoted = Array.ConvertAll(args, arg => "\"" + arg.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"");
        start.Arguments = String.Join(" ", quoted);
        start.UseShellExecute = false;
        start.RedirectStandardOutput = true;
        start.RedirectStandardError = true;
        using (var process = Process.Start(start))
        {
            Console.Out.Write(process.StandardOutput.ReadToEnd());
            Console.Error.Write(process.StandardError.ReadToEnd());
            process.WaitForExit();
            return process.ExitCode;
        }
    }
}
