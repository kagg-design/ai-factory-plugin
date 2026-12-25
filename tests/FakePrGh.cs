using System;
using System.IO;
using System.Text;
using System.Diagnostics;
using System.Text.RegularExpressions;

public static class FakePrGh
{
    public static int Main(string[] args)
    {
        // The real client writes UTF-8 whatever the console code page is.
        Console.SetOut(new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true });
        if (args.Length >= 2 && args[0] == "pr" && args[1] == "checks")
        {
            string checkCountPath = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_CHECK_COUNT") ?? "";
            if (checkCountPath.Length > 0)
            {
                int count = 0;
                if (File.Exists(checkCountPath)) Int32.TryParse(File.ReadAllText(checkCountPath), out count);
                File.WriteAllText(checkCountPath, (count + 1).ToString());
            }
            string prChecks = Environment.GetEnvironmentVariable(
                Array.IndexOf(args, "20") >= 0 ? "FACTORY_TEST_PR_PEER_CHECKS" : "FACTORY_TEST_PR_CHECKS") ?? "";
            if (prChecks.Length == 0) { Console.Error.WriteLine("no checks reported on the branch"); return 1; }
            Console.WriteLine(prChecks);
            if (prChecks.Contains("\"bucket\":\"pending\"")) return 8;
            if (prChecks.Contains("\"bucket\":\"fail\"") || prChecks.Contains("\"bucket\":\"cancel\"")) return 1;
            return 0;
        }
        string requestLog = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_LOG") ?? "";
        if (requestLog.Length > 0) File.AppendAllText(requestLog, String.Join(" ", args) + "\n");
        string statePath = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_STATE") ?? "";
        string response = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_RESPONSE") ?? "";
        string countPath = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_COUNT") ?? "";
        string checks = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_CHECK_RUNS") ?? "{\"total_count\":0,\"check_runs\":[]}";
        string statuses = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_STATUSES") ?? "[]";
        string statusesSha = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_STATUSES_SHA") ?? "";
        string masterBase = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MASTER_BASE") ?? "";
        string masterHead = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MASTER_HEAD") ?? "";
        string baseStatuses = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MASTER_BASE_STATUSES") ?? "";
        string headStatuses = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MASTER_HEAD_STATUSES") ?? "";
        string baseWorkflows = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MASTER_BASE_WORKFLOWS") ?? "";
        string headWorkflows = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MASTER_HEAD_WORKFLOWS") ?? "";
        string promotionResponse = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_PROMOTION_RESPONSE") ?? "";
        string promotionState = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_PROMOTION_STATE") ?? "";
        string mergedResponse = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_MERGED_RESPONSE") ?? "";
        string peerResponse = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_PEER_RESPONSE") ?? "";
        string peerMergedResponse = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_PEER_MERGED_RESPONSE") ?? "";
        string peerStatePath = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_PEER_STATE") ?? "";
        if (statePath.Length == 0 || response.Length == 0 || args.Length == 0 || args[0] != "api") return 2;
        bool create = false;
        bool correctRepository = false;
        bool correctHead = false;
        bool correctBase = false;
        foreach (string arg in args) if (arg == "POST") create = true;
        // Requests with --input carry a JSON body. Keep the exact bytes for the test.
        string payload = "";
        int input = Array.IndexOf(args, "--input");
        if (input >= 0)
        {
            byte[] bytes = File.ReadAllBytes(args[input + 1]);
            File.WriteAllBytes(statePath + (create ? ".create" : ".patch"), bytes);
            payload = Encoding.UTF8.GetString(bytes);
        }
        if (Array.IndexOf(args, "repos/example/pr-pilot") >= 0)
        {
            string repository = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_REPOSITORY") ?? "";
            if (repository.Length == 0) { Console.Error.WriteLine("HTTP 404"); return 1; }
            Console.WriteLine(repository);
            return 0;
        }
        foreach (string arg in args)
        {
            if (arg.StartsWith("repos/example/pr-pilot/pulls")) correctRepository = true;
        }
        if (payload.Contains("\"head\":\"factory-worker/pr-pilot-1\"")) correctHead = true;
        if (payload.Contains("\"base\":\"develop\"")) correctBase = true;
        bool checkRuns = false, commitStatuses = false, masterStatus = false, workflowRuns = false, pullDetail = false, pullMerge = false, peerMerge = false, promotion = false, peer = false;
        foreach (string arg in args)
        {
            if (arg.Contains("/check-runs?")) checkRuns = true;
            if (arg.Contains("/statuses?")) commitStatuses = true;
            if (arg.Contains("/commits/") && arg.Contains("/status?")) masterStatus = true;
            if (arg.Contains("/actions/runs?")) workflowRuns = true;
            if (arg == "repos/example/pr-pilot/pulls/17") pullDetail = true;
            if (arg == "repos/example/pr-pilot/pulls/20") peer = true;
            if (arg == "repos/example/pr-pilot/pulls/17/merge") pullMerge = true;
            if (arg == "repos/example/pr-pilot/pulls/20/merge") peerMerge = true;
            if (arg == "repos/example/pr-pilot/pulls/18" || arg.Contains("factory-promote")) promotion = true;
        }
        if (!correctRepository && !checkRuns && !commitStatuses && !masterStatus && !workflowRuns) return 4;
        if (masterStatus || workflowRuns)
        {
            foreach (string arg in args)
            {
                if (masterBase.Length == 40 && (arg.Contains("/commits/" + masterBase + "/") || arg.Contains("head_sha=" + masterBase + "&")))
                {
                    Console.WriteLine(masterStatus ? baseStatuses : baseWorkflows);
                    return 0;
                }
                if (masterHead.Length == 40 && (arg.Contains("/commits/" + masterHead + "/") || arg.Contains("head_sha=" + masterHead + "&")))
                {
                    Console.WriteLine(masterStatus ? headStatuses : headWorkflows);
                    return 0;
                }
            }
        }
        if (masterStatus || workflowRuns) return 6;
        if (checkRuns) { Console.WriteLine(checks); return 0; }
        if (commitStatuses)
        {
            if (statusesSha.Length > 0)
            {
                bool exactSha = false;
                foreach (string arg in args) if (arg.Contains("/commits/" + statusesSha + "/statuses?")) exactSha = true;
                if (!exactSha) { Console.Error.WriteLine("Commit statuses requested for the wrong SHA."); return 6; }
            }
            Console.WriteLine(statuses);
            return 0;
        }
        if (peer) { Console.WriteLine(peerStatePath.Length > 0 && File.Exists(peerStatePath) ? File.ReadAllText(peerStatePath) : peerResponse); return 0; }
        if (Array.IndexOf(args, "PUT") >= 0 && (pullMerge || peerMerge))
        {
            string mergeResponse = peerMerge ? peerMergedResponse : mergedResponse;
            string mergeStatePath = peerMerge ? peerStatePath : statePath;
            if (mergeResponse.Length == 0 || mergeStatePath.Length == 0 || Array.IndexOf(args, "merge_method=merge") < 0) return 8;
            string mergeRepository = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MERGE_REPOSITORY") ?? "";
            string mergeRemote = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MERGE_REMOTE") ?? "";
            string mergeCommit = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_MERGE_COMMIT") ?? "";
            if (mergeRepository.Length == 0 || mergeRemote.Length == 0 || mergeCommit.Length != 40 ||
                Array.IndexOf(args, "sha=" + (Environment.GetEnvironmentVariable("FACTORY_TEST_PR_HEAD") ?? "")) < 0) return 9;
            var start = new ProcessStartInfo("git", "-C \"" + mergeRepository + "\" push \"" + mergeRemote + "\" \"" + mergeCommit + ":refs/heads/develop\"");
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            start.RedirectStandardError = true;
            using (var process = Process.Start(start))
            {
                string errors = process.StandardError.ReadToEnd();
                process.WaitForExit();
                if (process.ExitCode != 0) { Console.Error.WriteLine(errors); return 10; }
            }
            File.WriteAllText(mergeStatePath, mergeResponse, new UTF8Encoding(false));
            Console.WriteLine("{\"merged\":true}");
            return 0;
        }
        if (create)
        {
            if (promotion)
            {
                if (promotionResponse.Length == 0 || promotionState.Length == 0) return 7;
                if (!File.Exists(promotionState)) File.WriteAllText(promotionState, promotionResponse, new UTF8Encoding(false));
                Console.WriteLine(File.ReadAllText(promotionState));
                return 0;
            }
            if (!correctHead || !correctBase) return 5;
            if (File.Exists(statePath)) return 3;
            File.WriteAllText(statePath, WithBody(response, payload), new UTF8Encoding(false));
            int count = 0;
            if (File.Exists(countPath)) Int32.TryParse(File.ReadAllText(countPath), out count);
            if (countPath.Length != 0) File.WriteAllText(countPath, (count + 1).ToString());
            // GitHub can create the PR and still lose the answer.
            if (Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_LOST_ANSWER") == "1") { Console.Error.WriteLine("HTTP 502"); return 1; }
            Console.WriteLine(response);
            return 0;
        }
        if (pullDetail && Array.IndexOf(args, "PATCH") >= 0)
        {
            if (Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_LOST_ANSWER") == "1") { Console.Error.WriteLine("HTTP 502"); return 1; }
            File.WriteAllText(statePath, WithBody(File.ReadAllText(statePath), payload), new UTF8Encoding(false));
            Console.WriteLine("{}");
            return 0;
        }
        if (promotion) {
            if (args.Length > 0 && Array.IndexOf(args, "repos/example/pr-pilot/pulls/18") >= 0)
                Console.WriteLine(File.Exists(promotionState) ? File.ReadAllText(promotionState) : "{}");
            else Console.WriteLine(File.Exists(promotionState) ? "[" + File.ReadAllText(promotionState) + "]" : "[]");
        }
        else if (pullDetail)
        {
            string firstResponse = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_FIRST_RESPONSE") ?? "";
            string firstRead = statePath + ".first-read";
            if (firstResponse.Length > 0 && !File.Exists(firstRead))
            {
                File.WriteAllText(firstRead, firstResponse);
                Console.WriteLine(firstResponse);
            }
            else Console.WriteLine(File.Exists(statePath) ? File.ReadAllText(statePath) : "{}");
        }
        else
        {
            string firstListResponse = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_GH_FIRST_LIST_RESPONSE") ?? "";
            string firstListRead = statePath + ".first-list-read";
            if (firstListResponse.Length > 0 && !File.Exists(firstListRead))
            {
                File.WriteAllText(firstListRead, firstListResponse);
                Console.WriteLine("[" + firstListResponse + "]");
            }
            else
            {
                // "@HEAD@" follows the published ref, as the head of a real PR does.
                string liveRef = Environment.GetEnvironmentVariable("FACTORY_TEST_PR_LIVE_REF") ?? "";
                string head = liveRef.Length > 0 && File.Exists(liveRef) ? File.ReadAllText(liveRef).Trim() : "";
                Console.WriteLine(File.Exists(statePath) ? "[" + File.ReadAllText(statePath).Replace("@HEAD@", head) + "]" : "[]");
            }
        }
        return 0;
    }

    static string WithBody(string pull, string payload)
    {
        const string pattern = "\"body\":(\"(?:[^\"\\\\]|\\\\.)*\")";
        Match body = Regex.Match(payload, pattern);
        if (!body.Success) return pull;
        pull = Regex.Replace(pull, "," + pattern, "").TrimEnd();
        return pull.Substring(0, pull.Length - 1) + ",\"body\":" + body.Groups[1].Value + "}";
    }
}
