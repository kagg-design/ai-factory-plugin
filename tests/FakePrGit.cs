using System;
using System.Diagnostics;
using System.IO;
using System.Threading;

// Read the fixture's bare refs directly and use its preseeded tracking refs.
// Avoid Git for Windows spawning sh.exe for transport in restricted test hosts.
public static class FakePrGit
{
    public static int Main(string[] args)
    {
        if (args.Length == 1 && args[0] == "--hold") { Thread.Sleep(60000); return 0; }
        foreach (string arg in args) if (arg == "fetch") return 0;
        string bareRemote = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_BARE_REMOTE") ?? "";
        // The GitHub-shaped push URL can name another bare repository.
        string pushRemote = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_PUSH_REMOTE") ?? bareRemote;
        string scenarioPath = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_PUSH_SCENARIO") ?? "";
        string scenario = scenarioPath.Length > 0 && File.Exists(scenarioPath) ? File.ReadAllText(scenarioPath).Trim() : "";
        if (bareRemote.Length > 0 && args.Length == 6 && args[0] == "-C" && args[2] == "ls-remote" && args[3] == "--heads")
        {
            bool atPushUrl = args[4].StartsWith("git@github.com:");
            Log("ls-remote " + (atPushUrl ? "push-url " : args[4] + " ") + args[5]);
            if (scenario == "slow-read") { File.Delete(scenarioPath); Thread.Sleep(4000); }
            if (scenario == "unreadable" && args[5].Contains("factory-worker/"))
            {
                File.Delete(scenarioPath);
                Console.Error.WriteLine("fatal: could not read from the remote repository");
                return 128;
            }
            if (atPushUrl || args[4] == "origin")
                args = new[] { "-C", atPushUrl ? pushRemote : bareRemote, "for-each-ref", "--format=%(objectname)%09%(refname)", args[5] };
        }
        else if (pushRemote.Length > 0 && args.Length > 4 && args[2] == "push" && args[args.Length - 2] == "origin")
        {
            Log(String.Join(" ", args, 2, args.Length - 2));
            args[args.Length - 2] = pushRemote;
            if (scenario.Length > 0)
            {
                // A scenario applies to one push: "<action> [sha]".
                string[] step = scenario.Split(' ');
                File.Delete(scenarioPath);
                if (step[0] == "reject")
                {
                    for (int line = 0; line < 400; line++) Console.Error.WriteLine("hook output line " + line);
                    Console.Error.WriteLine("pre-push hook declined");
                    return 1;
                }
                if (step[0] == "reject-held")
                {
                    Console.Error.WriteLine("pre-push hook left a child");
                    Process.Start(new ProcessStartInfo(Process.GetCurrentProcess().MainModule.FileName, "--hold") { UseShellExecute = false });
                    return 1;
                }
                string[] target = args[args.Length - 1].Split(':');
                string sha = step.Length > 1 ? step[1] : target[0];
                if (step[0] == "accept" || step[0] == "hide")
                    using (var update = Process.Start(new ProcessStartInfo(Environment.GetEnvironmentVariable("FACTORY_TEST_PR_REAL_GIT"),
                        "-C \"" + pushRemote + "\" update-ref " + target[1] + " " + sha) { UseShellExecute = false })) update.WaitForExit();
                if (step[0] == "hide") File.WriteAllText(scenarioPath, "unreadable");
                bool release = step[0] == "wait";
                // The child inherits the output streams, like a transport helper.
                Process.Start(new ProcessStartInfo(Process.GetCurrentProcess().MainModule.FileName, "--hold") { UseShellExecute = false });
                for (int i = 0; i < 2400 && !(release && File.Exists(scenarioPath + ".release")); i++) Thread.Sleep(50);
                if (!release) return 0;
            }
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

    static void Log(string line)
    {
        string path = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GIT_LOG") ?? "";
        if (path.Length > 0) File.AppendAllText(path, line + "\n");
    }
}
