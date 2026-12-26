using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

public static class FakeClaude
{
    private const string SessionId = "11111111-2222-4333-8444-555555555555";

    private static string Env(string name)
    {
        return Environment.GetEnvironmentVariable(name) ?? "";
    }

    private static bool Has(string[] args, string value)
    {
        foreach (string arg in args)
        {
            if (arg == value) return true;
        }
        return false;
    }

    private static string After(string[] args, string value)
    {
        for (int index = 0; index + 1 < args.Length; index++)
        {
            if (args[index] == value) return args[index + 1];
        }
        return "";
    }

    private static string Json(string value)
    {
        return value.Replace("\\", "\\\\").Replace("\"", "\\\"");
    }

    private static int Increment(string path)
    {
        if (String.IsNullOrEmpty(path)) return 1;
        int count = 0;
        if (File.Exists(path)) Int32.TryParse(File.ReadAllText(path).Trim(), out count);
        count++;
        File.WriteAllText(path, count.ToString(), new UTF8Encoding(false));
        return count;
    }

    private sealed class SessionRow
    {
        public string Id;
        public string SessionId;
        public string Cwd;
        public string Name;
        public string State;
        public string Status;
        public bool HasPid;
        public string TranscriptPath;
        public long StartedAt;
        public string UpdatedAt;
    }

    private static void AppendEvent(string operation, params string[] values)
    {
        string path = Env("CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE");
        if (String.IsNullOrEmpty(path)) return;
        string[] fields = new string[values.Length + 1];
        fields[0] = operation;
        Array.Copy(values, 0, fields, 1, values.Length);
        File.AppendAllText(path, String.Join("\t", fields) + Environment.NewLine, new UTF8Encoding(false));
    }

    private static Dictionary<string, SessionRow> ReadSessions(string defaultCwd)
    {
        Dictionary<string, SessionRow> rows = new Dictionary<string, SessionRow>();
        rows["stale000"] = new SessionRow {
            Id = "stale000", SessionId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            Cwd = defaultCwd, Name = "factory-test-task-test-task", State = "stopped",
            TranscriptPath = "foreign-transcript"
        };
        rows["other999"] = new SessionRow {
            Id = "other999", SessionId = "99999999-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            Cwd = defaultCwd + "-other", Name = "factory-other-task-unrelated", State = "done",
            TranscriptPath = "other-transcript"
        };
        rows["orchestrator-static"] = new SessionRow {
            Id = "orchestrator-static", SessionId = "77777777-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            Cwd = defaultCwd, Name = "Claude Factory Orchestrator", State = "blocked", HasPid = true
        };

        string registry = Env("CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE");
        if (String.IsNullOrEmpty(registry) || !File.Exists(registry)) return rows;
        foreach (string line in File.ReadAllLines(registry))
        {
            string[] fields = line.Split('\t');
            if (fields.Length < 2) continue;
            string operation = fields[0];
            string id = fields[1];
            if (operation == "launch" && fields.Length >= 5)
            {
                rows[id] = new SessionRow {
                    Id = id,
                    SessionId = fields.Length > 5 && !String.IsNullOrEmpty(fields[5]) ? fields[5] : (id == "test1234" ? SessionId : id + "-session"),
                    Cwd = fields[2], Name = fields[3], State = fields[4],
                    TranscriptPath = id == "test1234" && !String.IsNullOrEmpty(Env("CLAUDE_FACTORY_TEST_TRANSCRIPT_PATH"))
                        ? Env("CLAUDE_FACTORY_TEST_TRANSCRIPT_PATH")
                        : (id == "test1234" ? "live-transcript" : id + "-transcript")
                };
                if (fields.Length > 6) Int64.TryParse(fields[6], out rows[id].StartedAt);
                if (fields.Length > 7) rows[id].UpdatedAt = fields[7];
                if (fields.Length > 8 && fields[8] == "consent") rows[id].TranscriptPath = "";
            }
            else if (operation == "stop" && rows.ContainsKey(id))
            {
                rows[id].State = "stopped";
                rows[id].HasPid = false;
            }
            else if (operation == "rm")
            {
                rows.Remove(id);
            }
            else if (operation == "respawn" && rows.ContainsKey(id))
            {
                rows[id].State = "working";
                rows[id].Status = "idle";
                rows[id].HasPid = true;
            }
        }
        return rows;
    }

    private static string SessionJson(SessionRow row)
    {
        string transcripts = Env("CLAUDE_FACTORY_TEST_ORCHESTRATOR_TRANSCRIPTS");
        if (!String.IsNullOrEmpty(transcripts) &&
            (row.Name.StartsWith("Claude Factory Orchestrator") || row.Name.StartsWith("Factory ")))
            row.TranscriptPath = Path.Combine(transcripts, row.SessionId + ".jsonl");
        string status = String.IsNullOrEmpty(row.Status) ? row.State : row.Status;
        string pid = row.HasPid ? "\"pid\":4242," : "";
        string updated = String.IsNullOrEmpty(row.UpdatedAt) ? "" : ",\"updatedAt\":\"" + Json(row.UpdatedAt) + "\"";
        string transcript = String.IsNullOrEmpty(row.TranscriptPath) ? "" :
            ",\"transcriptPath\":\"" + Json(row.TranscriptPath) + "\",\"lastAssistantMessage\":\"live\"";
        string permission = row.Id == Env("CLAUDE_FACTORY_TEST_PERMISSION_PROMPT_ID") && row.State == "blocked"
            ? ",\"waitingFor\":\"permission prompt\",\"pendingToolCall\":{\"name\":\"" +
              Json(Env("CLAUDE_FACTORY_TEST_PERMISSION_PROMPT_TOOL")) + "\"}"
            : "";
        string waitingFor = Env("CLAUDE_FACTORY_TEST_WAITING_FOR");
        if (permission == "" && row.Id == "test1234" && !String.IsNullOrEmpty(waitingFor))
            permission = ",\"waitingFor\":\"" + Json(waitingFor) + "\"";
        return "{" + pid + "\"id\":\"" + Json(row.Id) + "\",\"sessionId\":\"" +
            Json(row.SessionId) + "\",\"state\":\"" + Json(row.State) +
            "\",\"status\":\"" + Json(status) + "\",\"kind\":\"background\",\"name\":\"" +
            Json(row.Name) + "\",\"cwd\":\"" + Json(row.Cwd) + "\",\"startedAt\":" + row.StartedAt + updated + transcript + permission + "}";
    }

    public static int Main(string[] args)
    {
        Console.OutputEncoding = new UTF8Encoding(false);
        string executableLog = Env("CLAUDE_FACTORY_TEST_EXECUTABLE_LOG");
        if (!String.IsNullOrEmpty(executableLog))
            File.AppendAllText(executableLog, System.Reflection.Assembly.GetExecutingAssembly().Location + "\t" +
                String.Join(" ", args).Replace("\n", " ") + Environment.NewLine, new UTF8Encoding(false));
        if (args.Length > 0 && args[0] == "utf8-probe")
        {
            Console.WriteLine(Encoding.UTF8.GetString(Convert.FromBase64String(
                "0KLQtdGB0YIg0LrQuNGA0LjQu9C70LjRhtGLIOKAlCDQs9C+0YLQvtCy0L4="
            )));
            return 0;
        }

        if (args.Length > 0 && args[0] == "--print" && Env("CLAUDE_FACTORY_TEST_REVIEW") != "")
        {
            Console.In.ReadToEnd();
            Console.WriteLine(Env("CLAUDE_FACTORY_TEST_REVIEW"));
            return 0;
        }

        if (args.Length > 0 && args[0] == "--version")
        {
            string version = Env("CLAUDE_FACTORY_TEST_VERSION");
            if (String.IsNullOrEmpty(version)) version = "2.1.218";
            if (version == "hang") System.Threading.Thread.Sleep(90000);
            Console.WriteLine(version + " (Claude Code)");
            return 0;
        }

        if (args.Length > 0 && args[0] == "--help")
        {
            string help = Env("CLAUDE_FACTORY_TEST_HELP");
            if (help == "fail") return 7;
            if (help == "hang") System.Threading.Thread.Sleep(60000);
            Console.WriteLine("  --mcp-config <configs...>  Load MCP servers");
            if (Env("CLAUDE_FACTORY_TEST_NO_STRICT_MCP") != "1") Console.WriteLine("  --strict-mcp-config  Only use servers from --mcp-config");
            return 0;
        }

        if (args.Length > 0 && args[0] == "agents")
        {
            if (Env("CLAUDE_FACTORY_TEST_NO_AGENTS") == "1")
            {
                Console.WriteLine("[]");
                return 0;
            }
            string rawCwd = Env("CLAUDE_FACTORY_TEST_AGENT_CWD");
            string cwd = Json(rawCwd);
            string orchestratorSessionId = Env("CLAUDE_FACTORY_TEST_ORCHESTRATOR_SESSION_ID");
            if (!String.IsNullOrEmpty(orchestratorSessionId))
            {
                Console.WriteLine(
                    "[{\"id\":\"orch1234\",\"sessionId\":\"" + Json(orchestratorSessionId) +
                    "\",\"state\":\"blocked\",\"kind\":\"background\",\"name\":\"Claude Factory Orchestrator\",\"cwd\":\"" + cwd + "\",\"startedAt\":10}]"
                );
                return 0;
            }
            Dictionary<string, SessionRow> sessions = ReadSessions(rawCwd);
            string status = Env("CLAUDE_FACTORY_TEST_AGENT_STATUS");
            string liveStatus = Env("CLAUDE_FACTORY_TEST_AGENT_LIVE_STATUS");
            string liveTerminalId = Env("CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID");
            List<string> jsonRows = new List<string>();
            jsonRows.Add("{\"sessionId\":\"interactive-session\",\"status\":\"idle\",\"kind\":\"interactive\",\"name\":\"unrelated interactive session\",\"cwd\":\"" + cwd + "\"}");
            if (Env("CLAUDE_FACTORY_TEST_INTERACTIVE_ORCHESTRATOR") == "1")
            {
                jsonRows.Add("{\"sessionId\":\"interactive-orchestrator-session\",\"status\":\"working\",\"kind\":\"interactive\",\"name\":\"Claude Factory Orchestrator\",\"cwd\":\"" + cwd + "\"}");
            }
            foreach (SessionRow row in sessions.Values)
            {
                string transientFile = Env("CLAUDE_FACTORY_TEST_RESPAWN_TRANSIENT_FILE");
                if (!String.IsNullOrEmpty(transientFile) && File.Exists(transientFile) && File.ReadAllText(transientFile) == row.Id)
                {
                    row.SessionId = "eeeeeeee-1111-4222-8333-bbbbbbbbbbbb";
                    File.Delete(transientFile);
                }
                if (!String.IsNullOrEmpty(status) && row.Id == "test1234") row.State = status;
                if (!String.IsNullOrEmpty(liveStatus) && row.Id == "test1234") row.Status = liveStatus;
                if (row.Id == liveTerminalId && row.State != "stopped") { row.State = "done"; row.HasPid = true; }
                jsonRows.Add(SessionJson(row));
            }
            Console.WriteLine("[" + String.Join(",", jsonRows.ToArray()) + "]");
            return 0;
        }

        if (args.Length > 0 && args[0] == "stop")
        {
            string stoppedId = args.Length > 1 ? args[1] : "";
            string stopFile = Env("CLAUDE_FACTORY_TEST_STOP_FILE");
            if (!String.IsNullOrEmpty(stopFile))
            {
                File.AppendAllText(stopFile, stoppedId + Environment.NewLine, new UTF8Encoding(false));
            }
            if (Env("CLAUDE_FACTORY_TEST_STOP_FAIL_ID") == stoppedId) return 1;
            AppendEvent("stop", stoppedId);
            return 0;
        }

        if (args.Length > 0 && args[0] == "rm")
        {
            string removedId = args.Length > 1 ? args[1] : "";
            string rmFile = Env("CLAUDE_FACTORY_TEST_RM_FILE");
            if (!String.IsNullOrEmpty(rmFile))
            {
                File.AppendAllText(rmFile, removedId + Environment.NewLine, new UTF8Encoding(false));
            }
            string expectedPath = Env("CLAUDE_FACTORY_TEST_EXPECT_PATH_EXISTS_ON_RM");
            if (!String.IsNullOrEmpty(expectedPath) && !Directory.Exists(expectedPath)) return 2;
            bool fail = Env("CLAUDE_FACTORY_TEST_RM_FAIL") == "1" || Env("CLAUDE_FACTORY_TEST_RM_FAIL_ID") == removedId;
            if (!fail) AppendEvent("rm", removedId);
            return fail ? 1 : 0;
        }

        if (args.Length > 0 && args[0] == "mcp")
        {
            string mcpDirectory = Env("CLAUDE_FACTORY_TEST_MCP_DIRECTORY_FILE");
            if (!String.IsNullOrEmpty(mcpDirectory))
                File.WriteAllText(mcpDirectory, Directory.GetFileSystemEntries(".").Length + "\t" + Environment.CurrentDirectory, new UTF8Encoding(false));
            Console.WriteLine("asana: connected");
            return 0;
        }

        string argvFile = Env("CLAUDE_FACTORY_TEST_ARGV_FILE");
        if (!String.IsNullOrEmpty(argvFile))
        {
            File.WriteAllLines(argvFile, args, new UTF8Encoding(false));
        }
        if (Has(args, "--print"))
        {
            Console.WriteLine("cwd=" + Environment.CurrentDirectory + ";removed=" + Env("FACTORY_TEST_REMOVED") +
                ";added=" + Env("FACTORY_TEST_ADDED") + ";stdin=" + Console.In.ReadToEnd().Trim());
            return 0;
        }
        if (args.Length > 0 && args[0] == "attach")
        {
            return Env("CLAUDE_FACTORY_TEST_ATTACH_FAIL") == "1" ? 1 : 0;
        }
        if (args.Length > 1 && args[0] == "respawn")
        {
            string capture = Env("CLAUDE_FACTORY_TEST_RESPAWN_FILE");
            if (!String.IsNullOrEmpty(capture)) File.AppendAllText(capture, args[1] + Environment.NewLine);
            if (Env("CLAUDE_FACTORY_TEST_RESPAWN_FAIL") == "1") return 1;
            AppendEvent("respawn", args[1]);
            string transientFile = Env("CLAUDE_FACTORY_TEST_RESPAWN_TRANSIENT_FILE");
            if (!String.IsNullOrEmpty(transientFile)) File.WriteAllText(transientFile, args[1]);
            Console.WriteLine("respawned " + args[1]);
            return 0;
        }
        if (Has(args, "--bg") && Env("CLAUDE_FACTORY_ORCHESTRATOR") == "1" && !Has(args, "--agent"))
        {
            string backgroundArgv = Env("CLAUDE_FACTORY_TEST_BACKGROUND_ARGV_FILE");
            if (!String.IsNullOrEmpty(backgroundArgv)) File.WriteAllLines(backgroundArgv, args, new UTF8Encoding(false));
            string actorCapture = Env("CLAUDE_FACTORY_TEST_ORCHESTRATOR_ACTOR_FILE");
            if (!String.IsNullOrEmpty(actorCapture)) File.WriteAllText(actorCapture, "actor=" + Env("CLAUDE_FACTORY_EVENT_ACTOR"), new UTF8Encoding(false));
            Increment(Env("CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_COUNT_FILE"));
            string mode = Env("CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE");
            if (mode == "failure") { Console.Error.WriteLine("Synthetic launch failure"); return 1; }
            if (mode == "no-id") { Console.WriteLine("Synthetic launch response without identity"); return 0; }
            string uuid = After(args, "--resume");
            string rowId = "";
            if (!String.IsNullOrEmpty(uuid) && mode != "fork")
            {
                foreach (SessionRow existing in ReadSessions(Environment.CurrentDirectory).Values)
                    // Real Claude forks --bg --resume for an already registered
                    // background conversation. Reuse must go through respawn.
                    if (existing.SessionId == uuid) { mode = "fork"; break; }
            }
            if (String.IsNullOrEmpty(uuid) || mode == "fork") uuid = Guid.NewGuid().ToString();
            if (String.IsNullOrEmpty(rowId)) rowId = uuid.Substring(0, 8);
            if (mode != "invisible")
            {
                string cwd = Environment.CurrentDirectory + (mode == "wrong-repository" ? "-other" : "");
                string state = mode == "stopped" ? "stopped" : "blocked";
                AppendEvent("launch", rowId, cwd, After(args, "--name"), state, uuid, "9000");
            }
            Console.WriteLine("backgrounded - " + rowId + " - " + After(args, "--name"));
            Console.WriteLine("claude attach " + rowId);
            return 0;
        }
        string databaseCapture = Env("CLAUDE_FACTORY_TEST_DB_ENV_FILE");
        if (!String.IsNullOrEmpty(databaseCapture))
        {
            File.AppendAllText(
                databaseCapture,
                Env("DB_DATABASE") + Environment.NewLine,
                new UTF8Encoding(false)
            );
        }
        string promptCopy = Env("CLAUDE_FACTORY_TEST_PROMPT_COPY");
        string promptPath = Env("CLAUDE_FACTORY_PROMPT_PATH");
        if (!String.IsNullOrEmpty(promptCopy) && !String.IsNullOrEmpty(promptPath))
        {
            File.Copy(promptPath, promptCopy, true);
        }
        string systemPromptCopy = Env("CLAUDE_FACTORY_TEST_SYSTEM_PROMPT_COPY");
        string systemPromptPath = After(args, "--append-system-prompt-file");
        if (!String.IsNullOrEmpty(systemPromptCopy) && !String.IsNullOrEmpty(systemPromptPath))
        {
            File.Copy(systemPromptPath, systemPromptCopy, true);
        }

        int launchNumber = Increment(Env("CLAUDE_FACTORY_TEST_LAUNCH_COUNT_FILE"));
        string behavior = Env("CLAUDE_FACTORY_TEST_AGENT_BEHAVIOR");
        bool inline = Has(args, "--agents");
        bool systemPrompt = Has(args, "--append-system-prompt-file");
        bool fallback = Env("CLAUDE_FACTORY_TEST_MISSING_AGENT") == "1" ||
            behavior == "fallback-always" ||
            (behavior == "fallback-once" && !inline) ||
            (behavior == "fallback-to-system" && !systemPrompt) ||
            (behavior == "fallback-all-three" && !systemPrompt);
        bool systemFailure = systemPrompt && (
            behavior == "fallback-all-three" ||
            Env("CLAUDE_FACTORY_TEST_MISSING_AGENT") == "1"
        );
        string backgroundId = fallback || systemFailure ? "fallback" + launchNumber.ToString() : "test1234";
        if (Has(args, "--bg")) {
            string launchState = Env("CLAUDE_FACTORY_TEST_AGENT_STATUS");
            if (String.IsNullOrEmpty(launchState)) launchState = "working";
            // Unapproved project servers hold the session before its first
            // prompt. Record the wait instead of running any configured command.
            string mcpLog = Env("CLAUDE_FACTORY_TEST_MCP_LOG");
            bool isolated = Has(args, "--strict-mcp-config") && After(args, "--mcp-config") == "{\"mcpServers\":{}}";
            bool consent = !String.IsNullOrEmpty(mcpLog) && File.Exists(".mcp.json") && !isolated;
            if (!String.IsNullOrEmpty(mcpLog))
                File.AppendAllText(mcpLog, (consent ? "consent" : "prompt") + "\t" + String.Join("\t", args) + Environment.NewLine, new UTF8Encoding(false));
            AppendEvent("launch", backgroundId, Environment.CurrentDirectory, After(args, "--name"), launchState, "", "", "", consent ? "consent" : "");
        }
        if (fallback)
        {
            Console.Error.WriteLine(
                "Warning: agent " + After(args, "--agent") +
                " not found; using default agent template"
            );
        }
        if (Env("CLAUDE_FACTORY_TEST_SILENT") != "1")
        {
            Console.Error.WriteLine("Warning: benign background-launch warning");
        }
        Console.WriteLine("backgrounded - " + backgroundId + " - factory-test-task");
        Console.WriteLine("claude attach " + backgroundId);
        if (systemFailure) return 1;
        return 0;
    }
}
