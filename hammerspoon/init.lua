-- =============================================================
-- Audio Recording Toggle (Ctrl+Cmd+Option+R)
-- Records via QuickTime Player with webview control page
-- =============================================================

local CAPTR2_PATH = "/Users/shiloa/.local/bin/captr2"
local CAPTR2_SUMMARIZE_PATH = "/Users/shiloa/.local/bin/captr2-summarize"
local CAPTR2_ARCHIVE_PATH = "/Users/shiloa/.local/bin/captr2-archive"
local CAPTR2_SYNC_PATH = "/Users/shiloa/.local/bin/captr2-sync"
local CAPTR2_EMHUB_PATH = "/Users/shiloa/.local/bin/captr2-emhub"
-- Default transcription engine for the pipeline. Azure Speech fast transcribes in
-- native Hebrew (no English translation) and diarizes speakers; long files are
-- chunked to protect diarization quality. The phrase bank and speaker-count hints
-- below apply, and `--diarizer auto` re-diarizes locally with pyannote when the
-- cloud diarization collapses. Credentials come from .envrc via the captr2 wrapper.
local CAPTR2_ENGINE = "azure-speech-fast"
local CAPTR_ROOT = os.getenv("HOME") .. "/.captr2"
local RECORDINGS_DIR = CAPTR_ROOT .. "/recordings"
local TRANSCRIPTS_DIR = CAPTR_ROOT .. "/transcripts"
local SUMMARIES_DIR = CAPTR_ROOT .. "/summaries"
local ARCHIVE_DIR = CAPTR_ROOT .. "/archive"
local ARCHIVE_RECORDINGS_DIR = ARCHIVE_DIR .. "/recordings"
local ARCHIVE_TRANSCRIPTS_DIR = ARCHIVE_DIR .. "/transcripts"
local ARCHIVE_SUMMARIES_DIR = ARCHIVE_DIR .. "/summaries"
local PHRASE_BANK_PATH = CAPTR_ROOT .. "/phrase-bank.txt"
local LOG_PATH = CAPTR_ROOT .. "/hammerspoon.log"
local EVENTS_LOG_PATH = CAPTR_ROOT .. "/events.log"
local ARCHIVE_INTERVAL_SECONDS = 60 * 60
local archiveTimer = nil
local archiveTaskRunning = false
local syncTaskRunning = false

local OUTPUT_EXTENSIONS = {
    text = ".txt",
    json = ".json",
    markdown = ".md",
    html = ".html",
}

local TRANSCRIPT_FILE_EXTENSIONS = {
    [".txt"] = true,
    [".json"] = true,
    [".md"] = true,
    [".html"] = true,
}

local function shellQuote(value)
    return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function appleScriptQuote(value)
    return tostring(value):gsub("\\", "\\\\"):gsub('"', '\\"')
end

-- Escape % characters so a string can be used as the replacement argument of
-- string.gsub without it interpreting %<char> as a back-reference. Required
-- whenever the replacement comes from user/meeting content (e.g. utterance
-- samples containing "30%" or "100%" in Hebrew transcripts).
local function gsubLiteral(replacement)
    return (tostring(replacement):gsub("%%", "%%%%"))
end

local function taskOutput(stdOut, stdErr)
    if stdErr and stdErr ~= "" then return stdErr end
    if stdOut and stdOut ~= "" then return stdOut end
    return ""
end

local function ensureDirectory(path)
    local attrs = hs.fs.attributes(path)
    if attrs then
        return attrs.mode == "directory"
    end
    return hs.fs.mkdir(path) == true
end

local function pathJoin(dir, name)
    return dir .. "/" .. name
end

local function basename(path)
    return path:match("([^/]+)$") or path
end

local function basenameWithoutExt(path)
    local name = basename(path)
    return name:match("(.+)%..+$") or name
end

local function fileExtension(path)
    return (path:match("^.+(%.[^./]+)$") or ""):lower()
end

local function isSummaryFile(name)
    return name:match("%-meeting%-summary%.md$")
        or name:match("%-interview%-summary%.md$")
        or name:match("%-daily%-summary%.md$")
end

local function isTranscriptArtifact(name)
    return TRANSCRIPT_FILE_EXTENSIONS[fileExtension(name)] and not isSummaryFile(name)
end

local function ensureCaptrFolders()
    local ok = true
    ok = ensureDirectory(CAPTR_ROOT) and ok
    ok = ensureDirectory(RECORDINGS_DIR) and ok
    ok = ensureDirectory(TRANSCRIPTS_DIR) and ok
    ok = ensureDirectory(SUMMARIES_DIR) and ok
    ok = ensureDirectory(ARCHIVE_DIR) and ok
    ok = ensureDirectory(ARCHIVE_RECORDINGS_DIR) and ok
    ok = ensureDirectory(ARCHIVE_TRANSCRIPTS_DIR) and ok
    ok = ensureDirectory(ARCHIVE_SUMMARIES_DIR) and ok
    return ok
end

local function nextConflictPath(destinationPath)
    local dir = destinationPath:match("(.+)/[^/]+$") or CAPTR_ROOT
    local stem, ext = destinationPath:match("(.+)(%.[^./]+)$")
    if not stem then
        stem = destinationPath
        ext = ""
    end

    local candidate = stem .. "-legacy" .. ext
    local index = 2
    while hs.fs.attributes(candidate) do
        candidate = string.format("%s-legacy-%d%s", stem, index, ext)
        index = index + 1
    end
    return pathJoin(dir, basename(candidate))
end

local function appendLogLine(message)
    ensureDirectory(CAPTR_ROOT)
    local f = io.open(LOG_PATH, "a")
    if not f then
        print("Failed to open log file: " .. LOG_PATH)
        return
    end
    f:write(string.format("[%s] %s\n", os.date("%Y-%m-%d %H:%M:%S"), tostring(message)))
    f:close()
end

local function appendLogBlock(label, content)
    if not content or content == "" then return end
    ensureDirectory(CAPTR_ROOT)
    local normalized = tostring(content):gsub("\r\n", "\n")
    local f = io.open(LOG_PATH, "a")
    if not f then
        print("Failed to open log file: " .. LOG_PATH)
        return
    end
    f:write(string.format("[%s] %s\n%s", os.date("%Y-%m-%d %H:%M:%S"), label, normalized))
    if normalized:sub(-1) ~= "\n" then
        f:write("\n")
    end
    f:write("\n")
    f:close()
end

local function logTaskStream(label, stdOut, stdErr)
    if stdOut and stdOut ~= "" then
        appendLogBlock(label .. " stdout", stdOut)
    end
    if stdErr and stdErr ~= "" then
        appendLogBlock(label .. " stderr", stdErr)
    end
end

-- Background event log. The pipeline runs silently (no on-screen toasts); every
-- recording / transcription / summarize / archive event and every failure or
-- exception is appended here instead of being shown via hs.alert.show.
local function logEvent(message)
    ensureDirectory(CAPTR_ROOT)
    local f = io.open(EVENTS_LOG_PATH, "a")
    if not f then
        print("Failed to open events log: " .. EVENTS_LOG_PATH)
        return
    end
    f:write(string.format("[%s] %s\n", os.date("%Y-%m-%d %H:%M:%S"), tostring(message)))
    f:close()
end

local function migrateLegacyArtifacts()
    if not ensureCaptrFolders() then
        appendLogLine("failed to ensure captr folders before migration")
        return
    end

    for name in hs.fs.dir(RECORDINGS_DIR) do
        if name ~= "." and name ~= ".." then
            local sourcePath = pathJoin(RECORDINGS_DIR, name)
            local attrs = hs.fs.attributes(sourcePath)
            if attrs and attrs.mode == "file" then
                local destinationPath = nil
                if isSummaryFile(name) then
                    destinationPath = pathJoin(SUMMARIES_DIR, name)
                elseif isTranscriptArtifact(name) then
                    destinationPath = pathJoin(TRANSCRIPTS_DIR, name)
                end

                if destinationPath then
                    if hs.fs.attributes(destinationPath) then
                        local sourceFile = io.open(sourcePath, "rb")
                        local destinationFile = io.open(destinationPath, "rb")
                        local sourceContent = sourceFile and sourceFile:read("*a") or nil
                        local destinationContent = destinationFile and destinationFile:read("*a") or nil
                        if sourceFile then sourceFile:close() end
                        if destinationFile then destinationFile:close() end

                        if sourceContent and destinationContent and sourceContent == destinationContent then
                            local ok, err = os.remove(sourcePath)
                            if ok then
                                appendLogLine("removed duplicate migrated artifact: " .. sourcePath)
                            else
                                appendLogLine("failed to remove duplicate artifact: " .. sourcePath .. " error=" .. tostring(err))
                            end
                        else
                            local conflictPath = nextConflictPath(destinationPath)
                            local ok, err = os.rename(sourcePath, conflictPath)
                            if ok then
                                appendLogLine("migrated conflicting artifact: " .. sourcePath .. " -> " .. conflictPath)
                            else
                                appendLogLine(
                                    "failed to migrate conflicting artifact: "
                                        .. sourcePath
                                        .. " -> "
                                        .. conflictPath
                                        .. " error="
                                        .. tostring(err)
                                )
                            end
                        end
                    else
                        local ok, err = os.rename(sourcePath, destinationPath)
                        if ok then
                            appendLogLine("migrated artifact: " .. sourcePath .. " -> " .. destinationPath)
                        else
                            appendLogLine(
                                "failed to migrate artifact: "
                                    .. sourcePath
                                    .. " -> "
                                    .. destinationPath
                                    .. " error="
                                    .. tostring(err)
                            )
                        end
                    end
                end
            end
        end
    end
end

local function archiveOldArtifacts(reason)
    if archiveTaskRunning then
        appendLogLine("archive skipped: already running reason=" .. tostring(reason))
        return
    end

    if not hs.fs.attributes(CAPTR2_ARCHIVE_PATH) then
        appendLogLine("archive skipped: missing wrapper " .. CAPTR2_ARCHIVE_PATH)
        return
    end

    archiveTaskRunning = true
    local cmd = shellQuote(CAPTR2_ARCHIVE_PATH) .. " --quiet"
    appendLogLine("archive start: reason=" .. tostring(reason) .. " command=" .. cmd)
    hs.task.new("/bin/bash", function(exitCode, stdOut, stdErr)
        archiveTaskRunning = false
        appendLogLine("archive exit=" .. tostring(exitCode) .. " reason=" .. tostring(reason))
        logTaskStream("archive complete", stdOut, stdErr)
        if exitCode ~= 0 then
            logEvent("⚠️ Captr2 archive failed (exit " .. tostring(exitCode) .. ")", 5)
        end
    end, function(task, stdOut, stdErr)
        logTaskStream("archive stream", stdOut, stdErr)
        return true
    end, {"-c", cmd}):start()
end

-- Upload one finished meeting (recording + transcript + summary) to Azure Blob via
-- captr2-sync. This local-archives the artifacts and uploads only the diff. It is
-- non-fatal: a sync failure never blocks the pipeline (artifacts remain on disk).
local function syncMeetingArtifacts(transcriptPath, summaryPath)
    if not hs.fs.attributes(CAPTR2_SYNC_PATH) then
        appendLogLine("sync skipped: missing wrapper " .. CAPTR2_SYNC_PATH)
        return
    end
    local base = basenameWithoutExt(transcriptPath)
    local recordingPath = pathJoin(RECORDINGS_DIR, base .. ".m4a")
    local cmd = shellQuote(CAPTR2_SYNC_PATH)
    if hs.fs.attributes(recordingPath) then
        cmd = cmd .. " --recording " .. shellQuote(recordingPath)
    end
    cmd = cmd .. " --transcript " .. shellQuote(transcriptPath)
    cmd = cmd .. " --summary " .. shellQuote(summaryPath)
    cmd = cmd .. " --quiet"
    appendLogLine("sync start: transcript=" .. transcriptPath .. " command=" .. cmd)
    hs.task.new("/bin/bash", function(exitCode, stdOut, stdErr)
        appendLogLine("sync exit=" .. tostring(exitCode) .. " transcript=" .. transcriptPath)
        logTaskStream("sync complete", stdOut, stdErr)
        if exitCode ~= 0 then
            logEvent("⚠️ Captr2 cloud sync failed (exit " .. tostring(exitCode) .. ")", 4)
        end
    end, function(task, stdOut, stdErr)
        logTaskStream("sync stream", stdOut, stdErr)
        return true
    end, {"-c", cmd}):start()
end

-- Upload the finished meeting to EMHub (1:1 record for direct reports, otherwise a
-- meeting) via the emhub CLI. Non-fatal: failures never block the rest of the
-- pipeline, and onComplete always runs so sync still happens.
local function runEmhub(transcriptPath, summaryPath, onComplete)
    local function done()
        if onComplete then onComplete() end
    end
    if not hs.fs.attributes(CAPTR2_EMHUB_PATH) then
        appendLogLine("emhub skipped: missing wrapper " .. CAPTR2_EMHUB_PATH)
        return done()
    end
    if not (summaryPath and hs.fs.attributes(summaryPath)) then
        appendLogLine("emhub skipped: missing summary " .. tostring(summaryPath))
        return done()
    end
    local base = basenameWithoutExt(transcriptPath)
    local recordingPath = pathJoin(RECORDINGS_DIR, base .. ".m4a")
    local cmd = shellQuote(CAPTR2_EMHUB_PATH)
    if hs.fs.attributes(recordingPath) then
        cmd = cmd .. " --recording " .. shellQuote(recordingPath)
    end
    cmd = cmd .. " --transcript " .. shellQuote(transcriptPath)
    cmd = cmd .. " --summary " .. shellQuote(summaryPath)
    logEvent("🏢 EMHub upload...", 2)
    appendLogLine("emhub start: transcript=" .. transcriptPath .. " command=" .. cmd)
    hs.task.new("/bin/bash", function(exitCode, stdOut, stdErr)
        appendLogLine("emhub exit=" .. tostring(exitCode) .. " transcript=" .. transcriptPath)
        logTaskStream("emhub complete", stdOut, stdErr)
        if exitCode == 0 then
            logEvent("✅ EMHub upload complete", 3)
        else
            logEvent("⚠️ EMHub upload failed (exit " .. tostring(exitCode) .. ")", 4)
        end
        done()
    end, function(task, stdOut, stdErr)
        logTaskStream("emhub stream", stdOut, stdErr)
        return true
    end, {"-c", cmd}):start()
end

-- Upload any local archive files not yet in Azure Blob (diff-based; cheap when the
-- manifest is warm). Used at startup to catch artifacts archived while Hammerspoon
-- was not running. No-op when blob sync is unconfigured.
local function syncBackfill(reason)
    if syncTaskRunning then
        appendLogLine("sync backfill skipped: already running reason=" .. tostring(reason))
        return
    end
    if not hs.fs.attributes(CAPTR2_SYNC_PATH) then
        appendLogLine("sync backfill skipped: missing wrapper " .. CAPTR2_SYNC_PATH)
        return
    end
    syncTaskRunning = true
    local cmd = shellQuote(CAPTR2_SYNC_PATH) .. " --backfill --quiet"
    appendLogLine("sync backfill start: reason=" .. tostring(reason) .. " command=" .. cmd)
    hs.task.new("/bin/bash", function(exitCode, stdOut, stdErr)
        syncTaskRunning = false
        appendLogLine("sync backfill exit=" .. tostring(exitCode) .. " reason=" .. tostring(reason))
        logTaskStream("sync backfill complete", stdOut, stdErr)
    end, function(task, stdOut, stdErr)
        logTaskStream("sync backfill stream", stdOut, stdErr)
        return true
    end, {"-c", cmd}):start()
end

local function waitForFileReady(path, attemptsLeft, delaySeconds, lastSize, stableChecks, onReady, onTimeout)
    local attrs = hs.fs.attributes(path)
    local size = (attrs and attrs.mode == "file" and attrs.size) or 0

    if size > 0 then
        local nextStableChecks = (size == lastSize) and (stableChecks + 1) or 0
        if nextStableChecks >= 1 then
            onReady()
            return
        end
        if attemptsLeft <= 0 then
            onTimeout()
            return
        end
        hs.timer.doAfter(delaySeconds, function()
            waitForFileReady(path, attemptsLeft - 1, delaySeconds, size, nextStableChecks, onReady, onTimeout)
        end)
        return
    end

    if attemptsLeft <= 0 then
        onTimeout()
        return
    end

    hs.timer.doAfter(delaySeconds, function()
        waitForFileReady(path, attemptsLeft - 1, delaySeconds, size, 0, onReady, onTimeout)
    end)
end

-- Forward declaration: the recording state table is assigned further down.
-- Declared here so the QuickTime cleanup helpers below can read
-- recording.isRecording.
local recording

local function hideQuickTime()
    local app = hs.application.get("QuickTime Player")
    if app then
        app:hide()
        appendLogLine("quicktime hidden")
    end
end

local function forceQuitQuickTime(reason)
    local app = hs.application.get("QuickTime Player")
    if not (app and app:isRunning()) then
        appendLogLine("force-quit skipped, QuickTime not running (" .. tostring(reason) .. ")")
        return false
    end
    local pid = app:pid()
    appendLogLine("force-quitting QuickTime pid=" .. tostring(pid) .. " (" .. tostring(reason) .. ")")
    app:kill9()
    return true
end

-- Force-quit a QuickTime that wedged after a completed export/discard. The
-- recording-state guards make sure delayed cleanup never kills an active or
-- still-starting recording.
local function forceQuitLingeringQuickTime(reason)
    if recording and (recording.isRecording or recording.isStarting) then
        appendLogLine("force-quit skipped, recording active or starting (" .. tostring(reason) .. ")")
        return
    end
    forceQuitQuickTime(reason)
end

local function closeQuickTimeAfterExport()
    if recording and (recording.isRecording or recording.isStarting or recording.controlView) then
        appendLogLine("export cleanup skipped: a new recording is active, starting, or configured")
        return
    end
    recording.isCleaningUp = true

    local cleanupScript = [[
        with timeout of 5 seconds
            tell application "QuickTime Player"
                try
                    close every document saving no
                on error errMsg number errNum
                    return "close-error:" & errNum & ":" & errMsg
                end try
                delay 0.2
                try
                    quit
                on error errMsg number errNum
                    return "quit-error:" & errNum & ":" & errMsg
                end try
                return "ok"
            end tell
        end timeout
    ]]
    appendLogBlock("export cleanup applescript", cleanupScript)
    local cleanupTask = hs.task.new("/usr/bin/osascript", function(exitCode, stdOut, stdErr)
        appendLogLine("export cleanup exit=" .. tostring(exitCode))
        logTaskStream("export cleanup", stdOut, stdErr)
    end, function(task, stdOut, stdErr)
        logTaskStream("export cleanup stream", stdOut, stdErr)
        return true
    end, {"-e", cleanupScript})
    if not cleanupTask or not cleanupTask:start() then
        appendLogLine("export cleanup failed to launch")
        recording.isCleaningUp = false
        return
    end

    -- Safety net: the graceful close/quit above can wedge QuickTime (its close
    -- AppleEvent times out and leaves it pinned at ~100% CPU). Force it down a
    -- few seconds later so it can never block the next recording.
    hs.timer.doAfter(6, function()
        recording.isCleaningUp = false
        forceQuitLingeringQuickTime("post-export cleanup")
    end)
end

-- Assigns the forward-declared `recording` above (no `local`, so the QuickTime
-- cleanup helpers share this same table).
recording = {
    isRecording = false,
    isStarting = false,
    isExporting = false,
    isCleaningUp = false,
    outputFile = nil,
    menubar = nil,
    resumeMenubar = nil,
    startTime = nil,
    controlView = nil,
    renameView = nil,
    nameCorrectionView = nil,
    pendingAction = "transcribe",
    lastFailedTranscription = nil,
    settings = {
        lang = "auto",
        output = "html",
        maxSpeakers = "2",
        minSpeakers = "2",
        autoSummarize = true,
        meetingType = "meeting",
        interviewType = "phonescreen",
    },
}

-- Maximum automatic resume attempts after a transcription exits non-zero.
-- One automatic retry covers the common case of a single chunk timeout; if
-- that still fails, the user gets a persistent menubar entry to resume manually.
local MAX_AUTO_RESUME_ATTEMPTS = 1

local function getTimestamp()
    return os.date("%Y-%m-%d-%H-%M-%S")
end

local function formatElapsed()
    if not recording.startTime then return "00:00" end
    local elapsed = os.time() - recording.startTime
    return string.format("%02d:%02d", math.floor(elapsed / 60), elapsed % 60)
end

-- ---- Menubar (forward declaration) ----
local function updateMenubar() end

-- ---- Pipeline functions ----

local function deriveTranscriptPath(audioPath)
    local format = recording.settings.output or "html"
    local ext = OUTPUT_EXTENSIONS[format] or ".html"
    return pathJoin(TRANSCRIPTS_DIR, basenameWithoutExt(audioPath) .. ext)
end

local function deriveSummaryPath(transcriptPath)
    local basename = basenameWithoutExt(transcriptPath)
    if recording.settings.meetingType == "interview" then
        return pathJoin(SUMMARIES_DIR, basename .. "-interview-summary.md")
    end
    if recording.settings.meetingType == "daily" then
        return pathJoin(SUMMARIES_DIR, basename .. "-daily-summary.md")
    end
    return pathJoin(SUMMARIES_DIR, basename .. "-meeting-summary.md")
end

local function buildCaptr2Cmd(filePath)
    local s = recording.settings
    local cmd = string.format("%s -y -l %s -o %s", shellQuote(CAPTR2_PATH), shellQuote(s.lang), shellQuote(s.output))
    cmd = cmd .. " --engine " .. shellQuote(CAPTR2_ENGINE)
    cmd = cmd .. " --output-dir " .. shellQuote(TRANSCRIPTS_DIR)
    -- Speaker-count hints and phrase-bank hints apply to the Azure Speech
    -- engines (fast + LLM Speech). Other engines tune diarization their own
    -- way and ignore these flags, so skip them to keep the command clean.
    if CAPTR2_ENGINE == "azure-speech-fast" or CAPTR2_ENGINE == "azure-llm-speech" then
        if s.maxSpeakers and s.maxSpeakers ~= "" then
            cmd = cmd .. " --max-speakers " .. s.maxSpeakers
        end
        if s.minSpeakers and s.minSpeakers ~= "" then
            cmd = cmd .. " --min-speakers " .. s.minSpeakers
        end
        -- Re-diarize locally with pyannote (MPS) when the cloud diarization looks
        -- degenerate for the expected speaker count. Azure's own diarization can
        -- collapse a 1:1 into one voice on a single mixed-mono recording.
        cmd = cmd .. " --diarizer auto"
        -- Phrase bank carries product names and people names useful for both
        -- Hebrew (English terms spoken verbatim) and English meetings.
        local f = io.open(PHRASE_BANK_PATH, "r")
        if f then
            f:close()
            cmd = cmd .. " --phrase-file " .. shellQuote(PHRASE_BANK_PATH)
        end
    end
    return cmd .. " " .. shellQuote(filePath)
end

-- Forward declaration for post-summary name correction
local showNameCorrectionDialog

local function runSummarize(transcriptPath)
    local s = recording.settings
    local cmd = shellQuote(CAPTR2_SUMMARIZE_PATH)
    local summaryPath = deriveSummaryPath(transcriptPath)
    if s.meetingType == "interview" then
        cmd = cmd .. " --type interview --interview-type " .. shellQuote(s.interviewType)
    elseif s.meetingType == "daily" then
        cmd = cmd .. " --daily"
    end
    cmd = cmd .. " --output-dir " .. shellQuote(SUMMARIES_DIR)
    cmd = cmd .. " " .. shellQuote(transcriptPath)

    local typeLabel
    if s.meetingType == "interview" then
        typeLabel = "📋 Interview (" .. s.interviewType .. ")"
    elseif s.meetingType == "daily" then
        typeLabel = "📋 Daily Standup"
    else
        typeLabel = "📋 Meeting"
    end
    logEvent("🤖 Summarizing " .. typeLabel .. "...", 2)
    appendLogLine("summarize start: transcript=" .. transcriptPath .. " command=" .. cmd)
    hs.task.new("/bin/bash", function(exitCode, stdOut, stdErr)
        appendLogLine("summarize exit=" .. tostring(exitCode) .. " transcript=" .. transcriptPath)
        logTaskStream("summarize complete", stdOut, stdErr)
        if exitCode == 0 then
            logEvent("✅ Summary complete", 3)
            runEmhub(transcriptPath, summaryPath, function()
                syncMeetingArtifacts(transcriptPath, summaryPath)
                hs.timer.doAfter(1, function()
                    showNameCorrectionDialog(transcriptPath, summaryPath)
                end)
            end)
        else
            logEvent("⚠️ Summary failed (exit " .. tostring(exitCode) .. ")", 5)
            print("captr2-summarize output: " .. taskOutput(stdOut, stdErr))
        end
    end, function(task, stdOut, stdErr)
        logTaskStream("summarize stream", stdOut, stdErr)
        return true
    end, {"-c", cmd}):start()
end

local function showSummarizeDialog(transcriptPath)
    local button = hs.dialog.blockAlert("Summarize Transcript?",
        "Run AI meeting summary on:\n" .. transcriptPath, "Summarize", "Skip")
    if button == "Summarize" then
        runSummarize(transcriptPath)
    end
end

-- ---- Speaker rename ----

local function extractSpeakersFromTranscript(filePath)
    local f = io.open(filePath, "r")
    if not f then return nil, "rtl" end
    local content = f:read("*a")
    f:close()

    local direction = content:match('dir="(%a+)"') or "rtl"

    -- Decode the common HTML entities captr2.py emits so the rename dialog
    -- shows readable text instead of raw "&#x27;" / "&quot;" artifacts.
    -- &amp; must be last so we don't double-decode entities that contained &.
    local function decodeEntities(s)
        return s
            :gsub("&#[xX](%x+);", function(h)
                local n = tonumber(h, 16)
                if n and n >= 32 and n < 127 then return string.char(n) end
                return nil
            end)
            :gsub("&#(%d+);", function(d)
                local n = tonumber(d)
                if n and n >= 32 and n < 127 then return string.char(n) end
                return nil
            end)
            :gsub("&apos;", "'")
            :gsub("&quot;", '"')
            :gsub("&lt;", "<")
            :gsub("&gt;", ">")
            :gsub("&nbsp;", " ")
            :gsub("&amp;", "&")
    end

    -- Pass 1: extract utterances in chronological order.
    local utterances = {}
    for speaker, time, text in content:gmatch("(Guest_%d+)%[(%d+:%d+:%d+)%]:%s*([^\n<]+)") do
        local trimmed = decodeEntities(text):match("^%s*(.-)%s*$") or ""
        if #trimmed > 0 then
            table.insert(utterances, {speaker = speaker, time = time, text = trimmed})
        end
    end

    -- Pass 2: group consecutive same-speaker utterances into "paragraph" runs.
    -- A run is what one speaker said before someone else interrupted them, so
    -- the resulting paragraph reads as a continuous thought rather than a
    -- disjoint fragment. Each utterance's text is joined with a single space.
    local runs = {}
    for _, u in ipairs(utterances) do
        local last = runs[#runs]
        if last and last.speaker == u.speaker then
            last.text = last.text .. " " .. u.text
        else
            table.insert(runs, {speaker = u.speaker, time = u.time, text = u.text})
        end
    end

    -- Pass 3: bucket runs by speaker, preserving first-seen order so cards
    -- appear in the order each speaker first joined the conversation.
    local bySpeaker = {}
    local speakerOrder = {}
    for _, run in ipairs(runs) do
        if not bySpeaker[run.speaker] then
            bySpeaker[run.speaker] = {}
            table.insert(speakerOrder, run.speaker)
        end
        table.insert(bySpeaker[run.speaker], run)
    end

    -- Pass 4: pick the most substantive paragraphs per speaker. Strategy:
    -- rank by byte length descending, keep up to 2 paragraphs that meet a
    -- minimum size, then re-sort the kept set chronologically so the dialog
    -- reads top-down by meeting time.
    local MAX_PARAGRAPHS = 2
    local MAX_PARAGRAPH_BYTES = 700
    local MIN_PARAGRAPH_BYTES = 60

    local function clampParagraph(s, maxBytes)
        if #s <= maxBytes then return s end
        local cutAt = maxBytes
        for i = maxBytes, math.max(1, maxBytes - 80), -1 do
            if s:byte(i) == 32 then
                cutAt = i - 1
                break
            end
        end
        return s:sub(1, cutAt) .. "…"
    end

    local speakers = {}
    for _, speaker in ipairs(speakerOrder) do
        local runList = bySpeaker[speaker]
        table.sort(runList, function(a, b) return #a.text > #b.text end)

        local kept = {}
        for i = 1, math.min(MAX_PARAGRAPHS, #runList) do
            local r = runList[i]
            if #r.text >= MIN_PARAGRAPH_BYTES or #kept == 0 then
                table.insert(kept, {time = r.time, text = clampParagraph(r.text, MAX_PARAGRAPH_BYTES)})
            end
        end

        table.sort(kept, function(a, b) return a.time < b.time end)
        speakers[speaker] = kept
    end

    return speakerOrder, direction, speakers
end

local function renameSpeakersInFile(filePath, nameMap)
    local f = io.open(filePath, "r")
    if not f then
        appendLogLine("rename failed to open for read: " .. filePath)
        return false
    end
    local content = f:read("*a")
    f:close()
    for guest, realName in pairs(nameMap) do
        if realName and realName ~= "" and realName ~= guest then
            content = content:gsub(guest, gsubLiteral(realName))
        end
    end
    f = io.open(filePath, "w")
    if not f then
        appendLogLine("rename failed to open for write: " .. filePath)
        return false
    end
    f:write(content)
    f:close()
    appendLogLine("updated names in file: " .. filePath)
    return true
end

local RENAME_SPEAKERS_HTML = [[
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    background: #1e1e1e; color: #e0e0e0;
    padding: 24px; user-select: none;
    -webkit-user-select: none;
    overflow-y: auto;
  }
  h2 { font-size: 18px; margin-bottom: 6px; color: #fff; }
  .subtitle { font-size: 12px; color: #888; margin-bottom: 18px; }
  .speaker-card {
    margin-bottom: 16px; padding: 14px;
    border-radius: 8px; border: 1px solid #444;
    background: #2a2a2a;
  }
  .speaker-header {
    display: flex; align-items: center; gap: 10px;
    margin-bottom: 10px;
  }
  .speaker-badge {
    font-size: 13px; font-weight: 600; padding: 3px 10px;
    border-radius: 12px; white-space: nowrap;
  }
  .color-0 { background: #1a2a44; color: #5b8def; }
  .color-1 { background: #2a1a3a; color: #b388ff; }
  .color-2 { background: #1a2e24; color: #66bb6a; }
  .color-3 { background: #2e2214; color: #ffb74d; }
  .color-4 { background: #2e1a24; color: #ef5350; }
  .color-5 { background: #1a2e2e; color: #4dd0e1; }
  .color-6 { background: #2e2e1a; color: #dce775; }
  .color-7 { background: #241a2e; color: #ce93d8; }
  input.name-input {
    flex: 1; padding: 6px 10px; border-radius: 6px;
    border: 1px solid #555; background: #363636; color: #e0e0e0;
    font-size: 14px; outline: none;
  }
  input.name-input:focus { border-color: #0a84ff; }
  input.name-input::placeholder { color: #666; }
  .samples { list-style: none; padding: 0; margin: 0; }
  .samples li {
    font-size: 13px; color: #cfcfcf;
    padding: 10px 12px;
    margin-bottom: 6px;
    background: #232323;
    border-radius: 6px;
    border-left: 3px solid #555;
    line-height: 1.55;
    word-wrap: break-word;
    overflow-wrap: anywhere;
  }
  .samples li:last-child { margin-bottom: 0; }
  .samples .ts {
    display: inline-block;
    color: #7d8590;
    font-size: 11px;
    font-family: ui-monospace, "SF Mono", Menlo, monospace;
    margin-inline-end: 8px;
    direction: ltr;
    unicode-bidi: isolate;
    background: #1a1a1a;
    padding: 1px 6px;
    border-radius: 3px;
  }
  .buttons { display: flex; justify-content: flex-end; gap: 10px; margin-top: 18px; }
  button {
    padding: 8px 20px; border-radius: 6px; border: none;
    font-size: 14px; cursor: pointer; font-weight: 500;
  }
  .btn-skip { background: #444; color: #ccc; }
  .btn-skip:hover { background: #555; }
  .btn-apply { background: #0a84ff; color: #fff; }
  .btn-apply:hover { background: #0070e0; }
</style>
</head>
<body>
  <h2>👥 Rename Speakers</h2>
  <p class="subtitle">Each card shows the speaker's longest continuous turn(s) in the meeting. Use that context to identify them and enter a real name.</p>

  <div id="cards">SPEAKER_CARDS_PLACEHOLDER</div>

  <div class="buttons">
    <button class="btn-skip" onclick="doSkip()">Skip</button>
    <button class="btn-apply" onclick="doApply()">Apply & Continue</button>
  </div>

  <script>
    function doApply() {
      var nameMap = {};
      document.querySelectorAll("input.name-input").forEach(function(inp) {
        var val = inp.value.trim();
        if (val) nameMap[inp.dataset.guest] = val;
      });
      try { webkit.messageHandlers.speakerRename.postMessage({action: "apply", nameMap: nameMap}); } catch(e) {}
    }
    function doSkip() {
      try { webkit.messageHandlers.speakerRename.postMessage({action: "skip"}); } catch(e) {}
    }
    document.addEventListener("keydown", function(e) {
      if (e.key === "Enter" && e.metaKey) doApply();
    });
    var first = document.querySelector("input.name-input");
    if (first) first.focus();
  </script>
</body>
</html>
]]

local function escapeHtml(text)
    return text:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")
end

local function buildSpeakerCard(index, guest, samples, direction)
    local colorClass = "color-" .. ((index - 1) % 8)
    local sampleDir = (direction == "rtl") and ' dir="rtl" style="text-align:right;"' or ' dir="ltr"'
    local sampleItems = ""
    if #samples == 0 then
        sampleItems = '      <li class="empty">(this speaker made no substantive utterances)</li>\n'
    else
        for _, sample in ipairs(samples) do
            local time = sample.time or ""
            local text = sample.text or ""
            sampleItems = sampleItems
                .. '      <li' .. sampleDir .. '>'
                .. '<span class="ts">' .. escapeHtml(time) .. '</span>'
                .. escapeHtml(text)
                .. '</li>\n'
        end
    end
    return string.format([[
    <div class="speaker-card">
      <div class="speaker-header">
        <span class="speaker-badge %s">%s</span>
        <input type="text" class="name-input" data-guest="%s" placeholder="Enter real name…">
      </div>
      <ul class="samples">
%s      </ul>
    </div>]], colorClass, guest, guest, sampleItems)
end

local function showSpeakerRenameDialog(transcriptPath, onComplete)
    local speakerOrder, direction, speakers = extractSpeakersFromTranscript(transcriptPath)

    -- Skip if no Guest_N speakers found
    if not speakerOrder or #speakerOrder == 0 then
        appendLogLine("speaker rename skipped: no Guest_N speakers in " .. transcriptPath)
        if onComplete then onComplete() end
        return
    end

    -- Build speaker cards
    local cards = ""
    for i, guest in ipairs(speakerOrder) do
        cards = cards .. buildSpeakerCard(i, guest, speakers[guest] or {}, direction)
    end

    local html = RENAME_SPEAKERS_HTML:gsub("SPEAKER_CARDS_PLACEHOLDER", gsubLiteral(cards))

    local screenFrame = hs.screen.mainScreen():frame()
    local w, h = 620, math.min(160 + #speakerOrder * 220, screenFrame.h - 80)
    local x = screenFrame.x + (screenFrame.w - w) / 2
    local y = screenFrame.y + (screenFrame.h - h) / 3

    local uc = hs.webview.usercontent.new("speakerRename")
    uc:setCallback(function(msg)
        local body = msg.body
        appendLogLine("speaker rename dialog action=" .. tostring(body.action) .. " transcript=" .. transcriptPath)
        if recording.renameView then
            recording.renameView:delete()
            recording.renameView = nil
        end
        if body.action == "apply" and body.nameMap then
            local count = 0
            for _, _ in pairs(body.nameMap) do count = count + 1 end
            if count > 0 then
                if renameSpeakersInFile(transcriptPath, body.nameMap) then
                    logEvent("✅ Renamed " .. count .. " speaker(s)", 2)
                else
                    logEvent("⚠️ Failed to rename speakers", 3)
                end
            end
        end
        if onComplete then
            hs.timer.doAfter(0.5, onComplete)
        end
    end)

    recording.renameView = hs.webview.new(
        hs.geometry.rect(x, y, w, h), {}, uc
    )
    recording.renameView:windowStyle({"titled"})
    recording.renameView:allowTextEntry(true)
    recording.renameView:closeOnEscape(false)
    recording.renameView:deleteOnClose(false)
    recording.renameView:windowTitle("Rename Speakers")
    recording.renameView:darkMode(true)
    recording.renameView:html(html)
    recording.renameView:bringToFront(true)
    recording.renameView:show()
    appendLogLine("speaker rename dialog shown: transcript=" .. transcriptPath .. " speakers=" .. tostring(#speakerOrder))
end

-- ---- Post-summary name correction ----

local NAME_CORRECTION_HTML = [[
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    background: #1e1e1e; color: #e0e0e0;
    padding: 24px; user-select: none;
    -webkit-user-select: none;
    overflow-y: auto;
  }
  h2 { font-size: 18px; margin-bottom: 6px; color: #fff; }
  .subtitle { font-size: 12px; color: #888; margin-bottom: 18px; }
  .name-row {
    display: flex; align-items: center; gap: 10px;
    margin-bottom: 6px; padding: 8px 12px;
    border-radius: 6px; background: #2a2a2a; border: 1px solid #444;
  }
  .name-found {
    font-size: 13px; font-weight: 600; color: #e0a030;
    min-width: 100px; white-space: nowrap;
  }
  .name-arrow { color: #555; font-size: 14px; padding: 0 2px; }
  input.name-correct {
    flex: 1; padding: 5px 8px; border-radius: 5px;
    border: 1px solid #555; background: #363636; color: #e0e0e0;
    font-size: 13px; outline: none;
  }
  input.name-correct:focus { border-color: #0a84ff; }
  .name-context {
    font-size: 11px; color: #777; font-style: italic;
    margin: -2px 0 10px 12px; line-height: 1.4;
    overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  }
  .buttons { display: flex; justify-content: flex-end; gap: 10px; margin-top: 18px; }
  button {
    padding: 8px 20px; border-radius: 6px; border: none;
    font-size: 14px; cursor: pointer; font-weight: 500;
  }
  .btn-skip { background: #444; color: #ccc; }
  .btn-skip:hover { background: #555; }
  .btn-apply { background: #0a84ff; color: #fff; }
  .btn-apply:hover { background: #0070e0; }
</style>
</head>
<body>
  <h2>✏️ Correct Name Spellings</h2>
  <p class="subtitle">The summary identified these names. Fix any misspellings in the transcript.</p>

  <div id="names">NAME_ROWS_PLACEHOLDER</div>

  <div class="buttons">
    <button class="btn-skip" onclick="doSkip()">Skip</button>
    <button class="btn-apply" onclick="doApply()">Apply & Done</button>
  </div>

  <script>
    function doApply() {
      var corrections = {};
      document.querySelectorAll("input.name-correct").forEach(function(inp) {
        var original = inp.dataset.original;
        var corrected = inp.value.trim();
        if (corrected && corrected !== original) {
          corrections[original] = corrected;
        }
      });
      try { webkit.messageHandlers.nameCorrection.postMessage({action: "apply", corrections: corrections}); } catch(e) {}
    }
    function doSkip() {
      try { webkit.messageHandlers.nameCorrection.postMessage({action: "skip"}); } catch(e) {}
    }
    document.addEventListener("keydown", function(e) {
      if (e.key === "Enter" && e.metaKey) doApply();
    });
    var first = document.querySelector("input.name-correct");
    if (first) first.focus();
  </script>
</body>
</html>
]]

local function extractNamesFromFile(filePath)
    local f = io.open(filePath, "r")
    if not f then return {}, {} end
    local content = f:read("*a")
    f:close()

    local excludeWords = {
        "The", "This", "That", "They", "There", "Then", "What", "When",
        "Where", "Which", "While", "With", "Will", "Would", "Could",
        "Should", "Have", "Has", "Had", "Can", "May", "Not", "But",
        "And", "For", "Are", "Our", "Let", "Also", "Just", "Like",
        "How", "Why", "All", "One", "Two", "New", "Now", "Get",
        "Got", "His", "Her", "Yes", "Yet", "Its", "Use", "Try",
        "See", "Set", "Run", "Put", "End", "Add", "Key", "Way",
        "Top", "Per", "Due", "Each", "Next", "Last", "Only",
        "Summary", "Meeting", "Action", "Items", "Decision",
        "Owner", "Step", "Question", "Topic", "Note",
        "Guest", "Speaker", "Transcript", "Recording",
    }
    local excludeSet = {}
    for _, w in ipairs(excludeWords) do excludeSet[w] = true end

    local names = {}
    local nameOrder = {}
    local nameContexts = {}

    -- Find capitalized words that look like names (3-20 chars, starts uppercase, rest lowercase)
    for line in content:gmatch("[^\n]+") do
        for name in line:gmatch("%f[%w](%u%l%l+)%f[%W]") do
            if not excludeSet[name] and #name >= 3 and #name <= 20 then
                if not names[name] then
                    names[name] = true
                    table.insert(nameOrder, name)
                    -- Grab context
                    local snippet = line:match("^%s*(.-)%s*$") or line
                    if #snippet > 100 then
                        local pos = snippet:find(name, 1, true)
                        if pos then
                            local start = math.max(1, pos - 40)
                            snippet = "…" .. snippet:sub(start, start + 99) .. "…"
                        else
                            snippet = snippet:sub(1, 100) .. "…"
                        end
                    end
                    nameContexts[name] = snippet
                end
            end
        end
    end

    return nameOrder, nameContexts
end

local function fuzzyNameMatch(transcriptName, summaryNames)
    local tLower = transcriptName:lower()
    -- Exact match (case-insensitive)
    for _, sName in ipairs(summaryNames) do
        if sName:lower() == tLower then return sName end
    end
    -- Prefix match (transcript name is prefix of summary name or vice versa, min 3 chars)
    for _, sName in ipairs(summaryNames) do
        local sLower = sName:lower()
        if #tLower >= 3 and sLower:sub(1, #tLower) == tLower then return sName end
        if #sLower >= 3 and tLower:sub(1, #sLower) == sLower then return sName end
    end
    -- Substring match
    for _, sName in ipairs(summaryNames) do
        local sLower = sName:lower()
        if sLower:find(tLower, 1, true) or tLower:find(sLower, 1, true) then return sName end
    end
    return nil
end

showNameCorrectionDialog = function(transcriptPath, summaryPath)
    local summaryNames, _ = extractNamesFromFile(summaryPath)
    local transcriptNames, transcriptContexts = extractNamesFromFile(transcriptPath)

    if #summaryNames == 0 or #transcriptNames == 0 then
        appendLogLine("name correction skipped: insufficient names transcript=" .. transcriptPath .. " summary=" .. summaryPath)
        return
    end

    -- Build correction suggestions: transcript names that have a different-spelled match in summary
    local corrections = {}
    for _, tName in ipairs(transcriptNames) do
        local match = fuzzyNameMatch(tName, summaryNames)
        if match and match ~= tName then
            table.insert(corrections, {original = tName, suggested = match, context = transcriptContexts[tName] or ""})
        end
    end

    -- Skip if no corrections needed
    if #corrections == 0 then
        appendLogLine("name correction skipped: no corrections needed transcript=" .. transcriptPath .. " summary=" .. summaryPath)
        return
    end

    -- Build name rows HTML
    local direction = "ltr" -- summary/transcript names are typically Latin
    local f = io.open(transcriptPath, "r")
    if f then
        local peek = f:read(500) or ""
        f:close()
        if peek:match('dir="rtl"') then direction = "rtl" end
    end
    local contextDir = (direction == "rtl") and ' dir="rtl" style="text-align:right;"' or ''

    local rows = ""
    for _, c in ipairs(corrections) do
        rows = rows .. string.format([[
    <div class="name-row">
      <span class="name-found">%s</span>
      <span class="name-arrow">→</span>
      <input type="text" class="name-correct" data-original="%s" value="%s">
    </div>
    <div class="name-context"%s>"%s"</div>
]], escapeHtml(c.original), escapeHtml(c.original), escapeHtml(c.suggested), contextDir, escapeHtml(c.context))
    end

    local html = NAME_CORRECTION_HTML:gsub("NAME_ROWS_PLACEHOLDER", gsubLiteral(rows))

    local screenFrame = hs.screen.mainScreen():frame()
    local w, h = 520, math.min(140 + #corrections * 70, screenFrame.h - 100)
    local x = screenFrame.x + (screenFrame.w - w) / 2
    local y = screenFrame.y + (screenFrame.h - h) / 3

    local uc = hs.webview.usercontent.new("nameCorrection")
    uc:setCallback(function(msg)
        local body = msg.body
        appendLogLine("name correction dialog action=" .. tostring(body.action) .. " transcript=" .. transcriptPath)
        if recording.nameCorrectionView then
            recording.nameCorrectionView:delete()
            recording.nameCorrectionView = nil
        end
        if body.action == "apply" and body.corrections then
            local count = 0
            for _, _ in pairs(body.corrections) do count = count + 1 end
            if count > 0 then
                if renameSpeakersInFile(transcriptPath, body.corrections) then
                    logEvent("✅ Corrected " .. count .. " name(s)", 2)
                else
                    logEvent("⚠️ Failed to correct names", 3)
                end
            end
        end
    end)

    recording.nameCorrectionView = hs.webview.new(
        hs.geometry.rect(x, y, w, h), {}, uc
    )
    recording.nameCorrectionView:windowStyle({"titled"})
    recording.nameCorrectionView:allowTextEntry(true)
    recording.nameCorrectionView:closeOnEscape(false)
    recording.nameCorrectionView:deleteOnClose(false)
    recording.nameCorrectionView:windowTitle("Correct Name Spellings")
    recording.nameCorrectionView:darkMode(true)
    recording.nameCorrectionView:html(html)
    recording.nameCorrectionView:bringToFront(true)
    recording.nameCorrectionView:show()
    appendLogLine("name correction dialog shown: transcript=" .. transcriptPath .. " summary=" .. summaryPath)
end

-- ---- Post-transcription flow (rename → summarize → name correction) ----

local function postTranscriptionFlow(transcriptPath)
    local attrs = hs.fs.attributes(transcriptPath)
    if not attrs or attrs.mode ~= "file" then
        appendLogLine("post-transcription aborted: transcript missing " .. transcriptPath)
        logEvent("⚠️ Transcript missing after transcription", 5)
        return
    end
    appendLogLine("post-transcription flow start: transcript=" .. transcriptPath)
    showSpeakerRenameDialog(transcriptPath, function()
        appendLogLine("post-transcription flow continue: transcript=" .. transcriptPath .. " autoSummarize=" .. tostring(recording.settings.autoSummarize))
        if recording.settings.autoSummarize then
            runSummarize(transcriptPath)
        end
    end)
end

-- ---- Chunk cache & resume helpers ----

local function chunkCachePathFor(transcriptPath)
    return transcriptPath .. ".chunks.json"
end

local function chunkCacheExists(transcriptPath)
    local attrs = hs.fs.attributes(chunkCachePathFor(transcriptPath))
    return attrs and attrs.mode == "file" and (attrs.size or 0) > 0
end

local runTranscription  -- forward
local runFullPipeline   -- forward

local function clearResumeMenubar()
    if recording.resumeMenubar then
        recording.resumeMenubar:delete()
        recording.resumeMenubar = nil
    end
end

local function updateResumeMenubar()
    if recording.isRecording then
        clearResumeMenubar()
        return
    end
    local pending = recording.lastFailedTranscription
    if not pending or not chunkCacheExists(pending.transcriptPath) then
        clearResumeMenubar()
        return
    end
    if not recording.resumeMenubar then
        recording.resumeMenubar = hs.menubar.new()
    end
    local short = basename(pending.audioPath)
    recording.resumeMenubar:setTitle("⚠️📝")
    recording.resumeMenubar:setTooltip("Resume failed captr2 transcription: " .. short)
    recording.resumeMenubar:setMenu({
        { title = "🔁 Resume transcription: " .. short, fn = function()
            local action = pending.action
            local cmd = pending.cmd
            local audioPath = pending.audioPath
            recording.lastFailedTranscription = nil
            clearResumeMenubar()
            if action == "full_pipeline" then
                runFullPipeline(audioPath, { isResume = true })
            else
                runTranscription(cmd, audioPath, { isResume = true })
            end
        end },
        { title = "🗑 Discard cache (" .. short .. ")", fn = function()
            local cachePath = chunkCachePathFor(pending.transcriptPath)
            local ok, err = os.remove(cachePath)
            if ok then
                appendLogLine("resume cache discarded: " .. cachePath)
                logEvent("🗑 Discarded chunk cache", 2)
            else
                appendLogLine("resume cache discard failed: " .. cachePath .. " error=" .. tostring(err))
                logEvent("⚠️ Failed to discard cache", 3)
            end
            recording.lastFailedTranscription = nil
            clearResumeMenubar()
        end },
        { title = "-" },
        { title = "📂 " .. pending.transcriptPath, disabled = true },
    })
end

local function rememberFailedTranscription(action, cmd, audioPath, transcriptPath, attempts)
    recording.lastFailedTranscription = {
        action = action,
        cmd = cmd,
        audioPath = audioPath,
        transcriptPath = transcriptPath,
        attempts = attempts or 0,
    }
    updateResumeMenubar()
end

local function clearFailedTranscription()
    recording.lastFailedTranscription = nil
    updateResumeMenubar()
end

runTranscription = function(cmd, audioPath, opts)
    opts = opts or {}
    local attempt = opts.attempt or 1
    local prefix = (attempt > 1) and "🔁 Resuming transcription..." or "📝 Transcribing..."
    logEvent(prefix, 2)
    local transcriptPath = deriveTranscriptPath(audioPath)
    appendLogLine(
        "transcription start: audio=" .. audioPath
        .. " transcript=" .. transcriptPath
        .. " attempt=" .. tostring(attempt)
        .. " command=" .. cmd
    )
    hs.task.new("/bin/bash", function(exitCode, stdOut, stdErr)
        appendLogLine(
            "transcription exit=" .. tostring(exitCode)
            .. " audio=" .. audioPath
            .. " transcript=" .. transcriptPath
            .. " attempt=" .. tostring(attempt)
        )
        logTaskStream("transcription complete", stdOut, stdErr)
        if exitCode == 0 then
            clearFailedTranscription()
            waitForFileReady(transcriptPath, 20, 0.2, nil, 0, function()
                appendLogLine("transcript ready: " .. transcriptPath)
                logEvent("✅ Transcription complete", 3)
                hs.timer.doAfter(1, function() postTranscriptionFlow(transcriptPath) end)
            end, function()
                appendLogLine("transcript timeout: " .. transcriptPath)
                logEvent("⚠️ Transcript file not ready", 5)
            end)
        else
            print("captr2 output: " .. taskOutput(stdOut, stdErr))
            if attempt <= MAX_AUTO_RESUME_ATTEMPTS and chunkCacheExists(transcriptPath) then
                appendLogLine(
                    "transcription auto-resume scheduled: transcript=" .. transcriptPath
                    .. " next_attempt=" .. tostring(attempt + 1)
                )
                logEvent("⚠️ Transcription failed — auto-resuming from cache", 4)
                hs.timer.doAfter(10, function()
                    runTranscription(cmd, audioPath, { attempt = attempt + 1 })
                end)
            else
                logEvent("⚠️ Transcription failed (exit " .. tostring(exitCode) .. ")", 5)
                if chunkCacheExists(transcriptPath) then
                    appendLogLine("transcription resume cache available: " .. chunkCachePathFor(transcriptPath))
                    logEvent("🔁 Click 🔴 → menubar to resume", 5)
                    rememberFailedTranscription("transcribe", cmd, audioPath, transcriptPath, attempt)
                else
                    clearFailedTranscription()
                end
            end
        end
    end, function(task, stdOut, stdErr)
        logTaskStream("transcription stream", stdOut, stdErr)
        return true
    end, {"-c", cmd}):start()
end

runFullPipeline = function(filePath, opts)
    opts = opts or {}
    local attempt = opts.attempt or 1
    local cmd = buildCaptr2Cmd(filePath)
    local transcriptPath = deriveTranscriptPath(filePath)
    local prefix = (attempt > 1) and "🔁 Resuming transcription (auto)..." or "📝 Transcribing (auto)..."
    logEvent(prefix, 2)
    appendLogLine(
        "full-pipeline start: audio=" .. filePath
        .. " transcript=" .. transcriptPath
        .. " attempt=" .. tostring(attempt)
        .. " command=" .. cmd
    )
    hs.task.new("/bin/bash", function(exitCode, stdOut, stdErr)
        appendLogLine(
            "full-pipeline transcription exit=" .. tostring(exitCode)
            .. " audio=" .. filePath
            .. " transcript=" .. transcriptPath
            .. " attempt=" .. tostring(attempt)
        )
        logTaskStream("full-pipeline transcription complete", stdOut, stdErr)
        if exitCode == 0 then
            clearFailedTranscription()
            waitForFileReady(transcriptPath, 20, 0.2, nil, 0, function()
                appendLogLine("transcript ready: " .. transcriptPath)
                logEvent("✅ Transcription complete", 2)
                hs.timer.doAfter(1, function() postTranscriptionFlow(transcriptPath) end)
            end, function()
                appendLogLine("transcript timeout: " .. transcriptPath)
                logEvent("⚠️ Transcript file not ready", 5)
            end)
        else
            print("captr2 output: " .. taskOutput(stdOut, stdErr))
            if attempt <= MAX_AUTO_RESUME_ATTEMPTS and chunkCacheExists(transcriptPath) then
                appendLogLine(
                    "full-pipeline auto-resume scheduled: transcript=" .. transcriptPath
                    .. " next_attempt=" .. tostring(attempt + 1)
                )
                logEvent("⚠️ Transcription failed — auto-resuming from cache", 4)
                hs.timer.doAfter(10, function()
                    runFullPipeline(filePath, { attempt = attempt + 1 })
                end)
            else
                logEvent("⚠️ Transcription failed (exit " .. tostring(exitCode) .. ")", 5)
                if chunkCacheExists(transcriptPath) then
                    appendLogLine("full-pipeline resume cache available: " .. chunkCachePathFor(transcriptPath))
                    logEvent("🔁 Click 🔴 → menubar to resume", 5)
                    rememberFailedTranscription("full_pipeline", cmd, filePath, transcriptPath, attempt)
                else
                    clearFailedTranscription()
                end
            end
        end
    end, function(task, stdOut, stdErr)
        logTaskStream("full-pipeline transcription stream", stdOut, stdErr)
        return true
    end, {"-c", cmd}):start()
end

-- ---- Stop with action ----

local function trimNewRecording(filePath, onComplete)
    local cmd = shellQuote(CAPTR2_PATH) .. " --trim-silence-only " .. shellQuote(filePath)
    appendLogLine("silence trim start: file=" .. filePath .. " command=" .. cmd)
    logEvent("Preparing recording: trimming long silences")
    local trimTask = hs.task.new("/bin/bash", function(exitCode, stdOut, stdErr)
        appendLogLine("silence trim exit=" .. tostring(exitCode) .. " file=" .. filePath)
        logTaskStream("silence trim complete", stdOut, stdErr)
        if exitCode == 0 then
            logEvent("Recording ready after silence trimming: " .. filePath)
        elseif exitCode == 2 then
            logEvent("Recording has no audio above the silence threshold; original kept, transcription skipped: " .. filePath)
        else
            logEvent("Silence trimming failed; original kept, pipeline stopped: " .. filePath)
        end
        onComplete(exitCode == 0)
    end, function(task, stdOut, stdErr)
        logTaskStream("silence trim stream", stdOut, stdErr)
        return true
    end, {"-c", cmd})
    if not trimTask or not trimTask:start() then
        appendLogLine("silence trim failed to launch: file=" .. filePath)
        logEvent("Silence trimming could not start; original kept, pipeline stopped: " .. filePath)
        onComplete(false)
    end
end

local function stopWithAction(action)
    if not recording.isRecording then return end
    recording.pendingAction = action
    local savedFile = recording.outputFile

    local stopScript = [[
        with timeout of 10 seconds
            tell application "QuickTime Player"
                set theDoc to front document
                tell theDoc to stop
            end tell
        end timeout
    ]]
    appendLogBlock("recording stop applescript", stopScript)
    local ok, _, rawErr = hs.osascript.applescript(stopScript)

    recording.isRecording = false
    recording.startTime = nil
    updateMenubar()
    updateResumeMenubar()

    if not ok then
        local errorText = type(rawErr) == "table" and hs.inspect(rawErr) or tostring(rawErr)
        logEvent("⚠️ Failed to stop recording", 3)
        print("AppleScript error: " .. errorText)
        appendLogLine("recording failed to stop: file=" .. tostring(savedFile) .. " error=" .. errorText)
        if errorText:find("-1712", 1, true) or errorText:find("AppleEvent timed out", 1, true) then
            hs.timer.doAfter(0.5, function()
                forceQuitLingeringQuickTime("recording stop timeout")
            end)
        end
        return
    end

    if action == "discard" then
        local discardScript = [[
            with timeout of 5 seconds
                tell application "QuickTime Player"
                    close front document without saving
                    quit
                end tell
            end timeout
        ]]
        appendLogBlock("recording discard applescript", discardScript)
        local discardOk, _, discardErr = hs.osascript.applescript(discardScript)
        if not discardOk then
            local errorText = type(discardErr) == "table" and hs.inspect(discardErr) or tostring(discardErr)
            appendLogLine("recording discard cleanup failed: " .. errorText)
        end
        hs.timer.doAfter(6, function()
            forceQuitLingeringQuickTime("post-discard cleanup")
        end)
        logEvent("🗑 Recording discarded", 2)
        return
    end

    recording.isExporting = true
    logEvent("💾 Exporting recording...", 2)
    local exportScript = string.format([[
        tell application "QuickTime Player"
            delay 0.5
            set theDoc to front document
            export theDoc in POSIX file "%s" using settings preset "Audio Only"
            return "export-started"
        end tell
    ]], appleScriptQuote(savedFile))
    appendLogLine("export start: action=" .. tostring(action) .. " file=" .. savedFile)
    appendLogBlock("export applescript", exportScript)

    hs.task.new("/usr/bin/osascript", function(exitCode, stdOut, stdErr)
        appendLogLine("export exit=" .. tostring(exitCode) .. " file=" .. savedFile)
        logTaskStream("export complete", stdOut, stdErr)
        if exitCode ~= 0 then
            recording.isExporting = false
            logEvent("⚠️ Export failed", 3)
            print("Export error: " .. taskOutput(stdOut, stdErr))
            return
        end
        waitForFileReady(savedFile, 2400, 0.5, nil, 0, function()
            appendLogLine("export ready: file=" .. savedFile)
            logEvent("⏹ Saved: " .. savedFile, 3)
            closeQuickTimeAfterExport()

            -- Keep the export guard until trimming finishes, including Stop Only.
            -- Retries and resume paths never enter this new-recording boundary.
            trimNewRecording(savedFile, function(ready)
                recording.isExporting = false
                if not ready then return end
                if action == "full_pipeline" then
                    runFullPipeline(savedFile)
                elseif action == "transcribe" then
                    local cmd = buildCaptr2Cmd(savedFile)
                    runTranscription(cmd, savedFile)
                end
            end)
        end, function()
            recording.isExporting = false
            appendLogLine("export timeout: file=" .. savedFile)
            logEvent("⚠️ Export did not finish", 5)
            print("Exported file never became ready: " .. savedFile)
        end)
    end, function(task, stdOut, stdErr)
        logTaskStream("export stream", stdOut, stdErr)
        return true
    end, {"-e", exportScript}):start()
    hs.timer.doAfter(0.2, hideQuickTime)
end

-- ---- Menubar menu ----

local function buildSettingsSubmenu()
    local s = recording.settings

    -- Language submenu
    local langMenu = {}
    local languageOptions = {
        { value = "auto", label = "Auto (Hebrew / English)" },
        { value = "he", label = "Hebrew (he)" },
        { value = "en", label = "English (en)" },
    }
    for _, option in ipairs(languageOptions) do
        local lang = option.value
        table.insert(langMenu, {
            title = option.label,
            checked = (s.lang == lang),
            fn = function() recording.settings.lang = lang; logEvent("Language → " .. lang, 1) end,
        })
    end

    -- Output format submenu
    local outputMenu = {}
    for _, fmt in ipairs({"html", "markdown", "json", "text"}) do
        table.insert(outputMenu, {
            title = fmt,
            checked = (s.output == fmt),
            fn = function() recording.settings.output = fmt; logEvent("Output → " .. fmt, 1) end,
        })
    end

    -- Speaker count submenu builder
    local function buildSpeakerMenu(settingKey, label)
        local menu = {}
        table.insert(menu, {
            title = "(none)",
            checked = (s[settingKey] == "" or s[settingKey] == nil),
            fn = function() recording.settings[settingKey] = ""; logEvent(label .. " → auto", 1) end,
        })
        table.insert(menu, { title = "-" })
        for i = 1, 10 do
            local val = tostring(i)
            table.insert(menu, {
                title = val,
                checked = (s[settingKey] == val),
                fn = function() recording.settings[settingKey] = val; logEvent(label .. " → " .. val, 1) end,
            })
        end
        return menu
    end

    -- Auto-summarize toggle
    local sumLabel = s.autoSummarize and "✓ Auto-Summarize" or "✗ Auto-Summarize"

    -- Meeting type submenu
    local interviewTypes = {"phonescreen", "system-design", "problem-solving", "oop"}
    local interviewMenu = {}
    for _, itype in ipairs(interviewTypes) do
        table.insert(interviewMenu, {
            title = itype,
            checked = (s.meetingType == "interview" and s.interviewType == itype),
            fn = function()
                recording.settings.meetingType = "interview"
                recording.settings.interviewType = itype
                logEvent("Type → interview (" .. itype .. ")", 1)
            end,
        })
    end

    local meetingTypeMenu = {
        { title = "Meeting", checked = (s.meetingType == "meeting"),
          fn = function() recording.settings.meetingType = "meeting"; logEvent("Type → meeting", 1) end },
        { title = "Daily Standup", checked = (s.meetingType == "daily"),
          fn = function() recording.settings.meetingType = "daily"; logEvent("Type → daily standup", 1) end },
        { title = "-" },
        { title = "Interview", menu = interviewMenu },
    }

    return {
        { title = "Language", menu = langMenu },
        { title = "Output Format", menu = outputMenu },
        { title = "-" },
        { title = "Min Speakers", menu = buildSpeakerMenu("minSpeakers", "Min speakers") },
        { title = "Max Speakers", menu = buildSpeakerMenu("maxSpeakers", "Max speakers") },
        { title = "-" },
        { title = "Summary Type", menu = meetingTypeMenu },
        { title = sumLabel, fn = function()
            recording.settings.autoSummarize = not recording.settings.autoSummarize
            local state = recording.settings.autoSummarize and "on" or "off"
            logEvent("Auto-summarize → " .. state, 1)
        end },
    }
end

local function buildRecordingMenu()
    local filename = recording.outputFile and recording.outputFile:match("([^/]+)$") or "unknown"
    local s = recording.settings
    local speakerInfo = ""
    if s.minSpeakers ~= "" or s.maxSpeakers ~= "" then
        speakerInfo = " [" .. (s.minSpeakers ~= "" and s.minSpeakers or "?") .. "-" .. (s.maxSpeakers ~= "" and s.maxSpeakers or "?") .. " spk]"
    end
    local typeInfo = ""
    if s.meetingType == "interview" then
        typeInfo = " | " .. s.interviewType
    elseif s.meetingType == "daily" then
        typeInfo = " | daily"
    end
    return {
        { title = "⏹  Stop & Transcribe", fn = function() stopWithAction("transcribe") end },
        { title = "⏹  Stop Only", fn = function() stopWithAction("stop_only") end },
        { title = "⏹  Stop, Transcribe & Summarize", fn = function() stopWithAction("full_pipeline") end },
        { title = "-" },
        { title = "⚙  Settings", menu = buildSettingsSubmenu() },
        { title = "-" },
        { title = "🎙 " .. filename, disabled = true },
        { title = "⏱ Elapsed: " .. formatElapsed(), disabled = true },
        { title = "📋 " .. s.lang .. " / " .. s.output .. speakerInfo .. typeInfo, disabled = true },
        { title = "-" },
        { title = "❌ Discard Recording", fn = function() stopWithAction("discard") end },
    }
end

updateMenubar = function()
    if recording.isRecording then
        if not recording.menubar then
            recording.menubar = hs.menubar.new()
        end
        recording.menubar:setTitle("🔴")
        recording.menubar:setTooltip("Recording... Click for options")
        recording.menubar:setMenu(buildRecordingMenu)
    else
        if recording.menubar then
            recording.menubar:delete()
            recording.menubar = nil
        end
    end
end

-- ---- Begin recording (via QuickTime) ----

local function beginRecording(outputFile)
    if recording.isExporting then
        appendLogLine("recording start ignored: previous QuickTime export in progress")
        logEvent("⏳ Previous recording is still exporting", 2)
        return
    end
    if recording.isCleaningUp then
        appendLogLine("recording start ignored: QuickTime cleanup in progress")
        logEvent("⏳ QuickTime cleanup in progress", 2)
        return
    end
    if recording.isStarting then
        appendLogLine("recording start ignored: start already in progress")
        return
    end

    recording.outputFile = outputFile
    recording.startTime = nil
    recording.isStarting = true
    recording.pendingAction = "transcribe"
    appendLogLine("recording start requested: file=" .. outputFile)

    -- Run the QuickTime start sequence asynchronously via osascript. Using the
    -- blocking hs.osascript.applescript here froze Hammerspoon's main thread for
    -- the full activation + `delay 0.5` while the synchronous Apple events were
    -- in flight, which also left QuickTime unresponsive on cold start.
    local startScript = [[
        with timeout of 15 seconds
            tell application "QuickTime Player"
                activate
                new audio recording
                delay 0.5
                set theDoc to front document
                tell theDoc to start
                return "recording-started"
            end tell
        end timeout
    ]]
    appendLogBlock("recording start applescript", startScript)

    local function failStart(errorOutput)
        recording.isStarting = false
        recording.isRecording = false
        recording.startTime = nil
        recording.outputFile = nil
        logEvent("⚠️ Failed to start QuickTime recording", 3)
        print("AppleScript error: " .. errorOutput)
        appendLogLine("recording failed to start: file=" .. outputFile .. " error=" .. errorOutput)
    end

    local function startAttempt(attempt)
        appendLogLine("recording start attempt=" .. tostring(attempt) .. " file=" .. outputFile)
        local task = hs.task.new("/usr/bin/osascript", function(exitCode, stdOut, stdErr)
            local output = taskOutput(stdOut, stdErr)
            logTaskStream("recording start complete", stdOut, stdErr)
            if exitCode == 0 then
                recording.isStarting = false
                recording.isRecording = true
                recording.startTime = os.time()
                updateMenubar()
                updateResumeMenubar()
                logEvent("🎙 Recording...", 2)
                appendLogLine("recording started: file=" .. outputFile)
                return
            end

            local timedOut = output:find("-1712", 1, true)
                or output:find("AppleEvent timed out", 1, true)
            if attempt == 1 and timedOut then
                appendLogLine("recording start timed out; resetting QuickTime before one retry")
                forceQuitQuickTime("recording start timeout")
                hs.timer.doAfter(1, function()
                    if recording.isStarting then
                        startAttempt(2)
                    end
                end)
                return
            end

            failStart(output)
        end, {"-e", startScript})

        if not task or not task:start() then
            failStart("failed to launch /usr/bin/osascript")
        end
    end

    startAttempt(1)
end

-- ---- Control page HTML ----

local CONTROL_PAGE_HTML = [[
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    background: #1e1e1e; color: #e0e0e0;
    padding: 24px; user-select: none;
    -webkit-user-select: none;
  }
  h2 { font-size: 18px; margin-bottom: 20px; color: #fff; }
  h2 span { color: #ff4444; }
  .field { margin-bottom: 14px; }
  label {
    display: block; font-size: 12px; color: #999;
    margin-bottom: 4px; text-transform: uppercase; letter-spacing: 0.5px;
  }
  input, select {
    width: 100%; padding: 8px 10px; border-radius: 6px;
    border: 1px solid #444; background: #2a2a2a; color: #e0e0e0;
    font-size: 14px; outline: none;
  }
  input:focus, select:focus { border-color: #0a84ff; }
  select { -webkit-appearance: none; appearance: none;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='12' height='12' viewBox='0 0 12 12'%3E%3Cpath fill='%23999' d='M6 8L1 3h10z'/%3E%3C/svg%3E");
    background-repeat: no-repeat; background-position: right 10px center;
    padding-right: 30px;
  }
  .row { display: flex; gap: 12px; }
  .row .field { flex: 1; }
  .buttons { display: flex; justify-content: flex-end; gap: 10px; margin-top: 20px; }
  .checkbox-field { margin-bottom: 4px; }
  .checkbox-label {
    display: flex; align-items: center; gap: 8px;
    font-size: 13px; color: #ccc; cursor: pointer;
    text-transform: none; letter-spacing: 0;
  }
  .checkbox-label input[type="checkbox"] {
    width: auto; accent-color: #0a84ff;
  }
  button {
    padding: 8px 20px; border-radius: 6px; border: none;
    font-size: 14px; cursor: pointer; font-weight: 500;
  }
  .btn-cancel { background: #444; color: #ccc; }
  .btn-cancel:hover { background: #555; }
  .btn-record { background: #0a84ff; color: #fff; }
  .btn-record:hover { background: #0070e0; }
</style>
</head>
<body>
  <h2><span>🎙</span> Captr2 Recording</h2>

  <div class="field">
    <label>Recording Name</label>
    <input type="text" id="name" value="DEFAULT_NAME">
  </div>

  <div class="row">
    <div class="field">
      <label>Language</label>
      <select id="lang">
        <option value="auto" selected>Auto (Hebrew / English)</option>
        <option value="he">Hebrew (he)</option>
        <option value="en">English (en)</option>
      </select>
    </div>
    <div class="field">
      <label>Output Format</label>
      <select id="output">
        <option value="html" selected>HTML</option>
        <option value="markdown">Markdown</option>
        <option value="json">JSON</option>
        <option value="text">Text</option>
      </select>
    </div>
  </div>

  <div class="row">
    <div class="field">
      <label>Min Speakers</label>
      <input type="text" id="minSpeakers" value="2" placeholder="(auto)" pattern="[0-9]*" inputmode="numeric" style="text-align:center;">
    </div>
    <div class="field">
      <label>Max Speakers</label>
      <input type="text" id="maxSpeakers" value="2" placeholder="(auto)" pattern="[0-9]*" inputmode="numeric" style="text-align:center;">
    </div>
  </div>

  <div class="field checkbox-field">
    <label class="checkbox-label">
      <input type="checkbox" id="autoSummarize" checked>
      Auto-summarize after transcription
    </label>
  </div>

  <div class="row">
    <div class="field">
      <label>Summary Type</label>
      <select id="meetingType" onchange="toggleInterviewType()">
        <option value="meeting" selected>Meeting</option>
        <option value="daily">Daily Standup</option>
        <option value="interview">Interview</option>
      </select>
    </div>
    <div class="field" id="interviewTypeField" style="display:none;">
      <label>Interview Type</label>
      <select id="interviewType">
        <option value="phonescreen" selected>Phone Screen</option>
        <option value="system-design">System Design</option>
        <option value="problem-solving">Problem Solving</option>
        <option value="oop">OOP</option>
      </select>
    </div>
  </div>

  <div class="buttons">
    <button class="btn-cancel" onclick="doCancel()">Cancel</button>
    <button class="btn-record" onclick="doRecord()">▶ Record</button>
  </div>

  <script>
    function doRecord() {
      var msg = {
        action: "record",
        name: document.getElementById("name").value,
        lang: document.getElementById("lang").value,
        output: document.getElementById("output").value,
        minSpeakers: document.getElementById("minSpeakers").value,
        maxSpeakers: document.getElementById("maxSpeakers").value,
        autoSummarize: document.getElementById("autoSummarize").checked,
        meetingType: document.getElementById("meetingType").value,
        interviewType: document.getElementById("interviewType").value,
      };
      try { webkit.messageHandlers.captr2.postMessage(msg); } catch(e) {}
    }
    function doCancel() {
      try { webkit.messageHandlers.captr2.postMessage({action: "cancel"}); } catch(e) {}
    }
    function toggleInterviewType() {
      var mt = document.getElementById("meetingType").value;
      document.getElementById("interviewTypeField").style.display = (mt === "interview") ? "" : "none";
    }
    document.getElementById("name").focus();
    document.getElementById("name").select();
    // Retry focus after webview becomes active
    setTimeout(function() {
      document.getElementById("name").focus();
      document.getElementById("name").select();
    }, 200);
    document.addEventListener("keydown", function(e) {
      if (e.key === "Escape") doCancel();
      if (e.key === "Enter") doRecord();
    });
  </script>
</body>
</html>
]]

-- ---- Show control page ----

local function showControlPage()
    if recording.controlView then
        recording.controlView:delete()
        recording.controlView = nil
    end

    local defaultName = "recording-" .. getTimestamp()
    local html = CONTROL_PAGE_HTML:gsub("DEFAULT_NAME", gsubLiteral(defaultName))

    local screenFrame = hs.screen.mainScreen():frame()
    local w, h = 420, 420
    local x = screenFrame.x + (screenFrame.w - w) / 2
    local y = screenFrame.y + (screenFrame.h - h) / 3

    local uc = hs.webview.usercontent.new("captr2")
    uc:setCallback(function(msg)
        local body = msg.body
        if body.action == "cancel" then
            if recording.controlView then
                recording.controlView:delete()
                recording.controlView = nil
            end
            return
        end

        if body.action == "record" then
            -- Save settings
            recording.settings.lang = body.lang or "auto"
            recording.settings.output = body.output or "html"
            recording.settings.maxSpeakers = body.maxSpeakers or ""
            recording.settings.minSpeakers = body.minSpeakers or ""
            recording.settings.autoSummarize = (body.autoSummarize ~= false)
            recording.settings.meetingType = body.meetingType or "meeting"
            recording.settings.interviewType = body.interviewType or "phonescreen"

            local name = body.name or defaultName
            if name:sub(-4) == ".m4a" then name = name:sub(1, -5) end

            -- Close control page
            if recording.controlView then
                recording.controlView:delete()
                recording.controlView = nil
            end

            -- Start recording
            local outputFile = RECORDINGS_DIR .. "/" .. name .. ".m4a"
            beginRecording(outputFile)
        end
    end)

    recording.controlView = hs.webview.new(
        hs.geometry.rect(x, y, w, h), {}, uc
    )
    recording.controlView:windowStyle({"titled", "closable"})
    recording.controlView:allowTextEntry(true)
    recording.controlView:closeOnEscape(true)
    recording.controlView:deleteOnClose(true)
    recording.controlView:windowTitle("Captr2 Recording")
    recording.controlView:darkMode(true)
    recording.controlView:html(html)
    recording.controlView:bringToFront(true)
    recording.controlView:show()
    -- Ensure Hammerspoon is frontmost so the webview receives keyboard focus
    hs.application.get("Hammerspoon"):activate()
end

-- ---- Toggle ----

local function stopRecording()
    stopWithAction("transcribe")
end

local function toggleRecording()
    if recording.isExporting then
        appendLogLine("recording toggle ignored: previous QuickTime export in progress")
        logEvent("⏳ Previous recording is still exporting", 2)
    elseif recording.isCleaningUp then
        appendLogLine("recording toggle ignored: QuickTime cleanup in progress")
        logEvent("⏳ QuickTime cleanup in progress", 2)
    elseif recording.isStarting then
        appendLogLine("recording toggle ignored: QuickTime start already in progress")
        logEvent("⏳ QuickTime recording start already in progress", 2)
    elseif recording.isRecording then
        stopRecording()
    else
        archiveOldArtifacts("pre-recording")
        showControlPage()
    end
end

hs.hotkey.bind({"ctrl", "cmd", "alt"}, "R", toggleRecording)

-- ---- Resume pipeline (Ctrl+Cmd+Opt+E) ----
-- When a recording exists but a later phase failed (commonly transcription, which
-- you then repair by hand), resume the rest of the pipe for it. `resumeFrom` is the
-- entry point: "summarize" (transcript -> summary -> emhub -> sync), "emhub"
-- (reuse the existing summary -> emhub -> sync), or "sync" (archive + blob only).
local function resumePipeline(transcriptPath, resumeFrom)
    if not hs.fs.attributes(transcriptPath) then
        logEvent("⚠️ Resume: transcript missing", 4)
        return
    end
    local summaryPath = deriveSummaryPath(transcriptPath)
    appendLogLine("resume pipeline: from=" .. resumeFrom .. " transcript=" .. transcriptPath)
    if resumeFrom == "summarize" then
        runSummarize(transcriptPath)
    elseif resumeFrom == "emhub" then
        runEmhub(transcriptPath, summaryPath, function()
            syncMeetingArtifacts(transcriptPath, summaryPath)
        end)
    elseif resumeFrom == "sync" then
        syncMeetingArtifacts(transcriptPath, summaryPath)
    end
end

local function showResumeChooser()
    local rows = {}
    for file in hs.fs.dir(RECORDINGS_DIR) do
        if file:sub(-4) == ".m4a" then
            local base = file:sub(1, -5)
            local transcriptPath = pathJoin(TRANSCRIPTS_DIR, base .. ".html")
            if hs.fs.attributes(transcriptPath) then
                local rattr = hs.fs.attributes(pathJoin(RECORDINGS_DIR, file))
                table.insert(rows, {
                    base = base,
                    transcriptPath = transcriptPath,
                    hasSummary = hs.fs.attributes(deriveSummaryPath(transcriptPath)) ~= nil,
                    mtime = (rattr and rattr.modification) or 0,
                })
            end
        end
    end
    if #rows == 0 then
        hs.alert.show("No recordings with a transcript to resume")
        return
    end
    table.sort(rows, function(a, b) return a.mtime > b.mtime end)

    local choices = {}
    for _, r in ipairs(rows) do
        table.insert(choices, {
            text = r.base,
            subText = r.hasSummary and "transcript + summary present" or "transcript only (no summary yet)",
            transcriptPath = r.transcriptPath,
        })
    end

    local recChooser = hs.chooser.new(function(choice)
        if not choice then return end
        local phaseChooser = hs.chooser.new(function(pc)
            if not pc then return end
            resumePipeline(choice.transcriptPath, pc.phase)
        end)
        phaseChooser:choices({
            {text = "Summarize → EMHub → Sync", subText = "re-summarize the repaired transcript, then upload + sync", phase = "summarize"},
            {text = "EMHub → Sync", subText = "reuse the existing summary; upload to EMHub then sync", phase = "emhub"},
            {text = "Sync only", subText = "archive + Azure Blob upload only", phase = "sync"},
        })
        phaseChooser:placeholderText("Resume '" .. choice.text .. "' from…")
        phaseChooser:show()
    end)
    recChooser:choices(choices)
    recChooser:searchSubText(true)
    recChooser:placeholderText("Resume pipeline for which recording?")
    recChooser:show()
end

hs.hotkey.bind({"ctrl", "cmd", "alt"}, "E", showResumeChooser)

ensureCaptrFolders()
migrateLegacyArtifacts()
archiveOldArtifacts("startup")
syncBackfill("startup")
archiveTimer = hs.timer.doEvery(ARCHIVE_INTERVAL_SECONDS, function()
    archiveOldArtifacts("timer")
end)

-- Surface an orphan chunk cache (failed transcription from a previous Hammerspoon
-- session) so the user can resume it from the menubar without searching the disk.
local function detectOrphanChunkCache()
    local attrs = hs.fs.attributes(TRANSCRIPTS_DIR)
    if not attrs or attrs.mode ~= "directory" then return end
    local newestPath = nil
    local newestMtime = 0
    for entry in hs.fs.dir(TRANSCRIPTS_DIR) do
        if entry:sub(-12) == ".chunks.json" then
            local fullPath = pathJoin(TRANSCRIPTS_DIR, entry)
            local entryAttrs = hs.fs.attributes(fullPath)
            if entryAttrs and entryAttrs.mode == "file" and (entryAttrs.size or 0) > 0 then
                local mtime = entryAttrs.modification or 0
                if mtime > newestMtime then
                    newestMtime = mtime
                    newestPath = fullPath
                end
            end
        end
    end
    if not newestPath then return end
    local transcriptPath = newestPath:sub(1, -13) -- strip ".chunks.json"
    local transcriptName = basename(transcriptPath)
    local audioBase = basenameWithoutExt(transcriptName)
    local audioPath = pathJoin(RECORDINGS_DIR, audioBase .. ".m4a")
    if not hs.fs.attributes(audioPath) then
        appendLogLine("orphan chunk cache ignored (no source audio): " .. newestPath)
        return
    end
    local cmd = buildCaptr2Cmd(audioPath)
    rememberFailedTranscription("transcribe", cmd, audioPath, transcriptPath, 0)
    appendLogLine("orphan chunk cache detected: transcript=" .. transcriptPath .. " audio=" .. audioPath)
end

detectOrphanChunkCache()

-- Auto-reload config on save. The watcher must be retained in a module-level
-- (non-local) variable; otherwise Lua's GC can collect it and reloads stop
-- firing silently, which then strands users on stale code after a cp update.
captrConfigWatcher = hs.pathwatcher.new(os.getenv("HOME") .. "/.hammerspoon/", function(files)
    local doReload = false
    for _, file in pairs(files) do
        if file:sub(-4) == ".lua" then
            doReload = true
            break
        end
    end
    if doReload then
        hs.reload()
    end
end):start()

logEvent("⌨️ Hammerspoon loaded — Ctrl+Cmd+Opt+R to record · Ctrl+Cmd+Opt+E to resume", 2)

-- Keep this independent of the recording and monitor controls above.
do
    local ok, result = pcall(function()
        return dofile(os.getenv("HOME") .. "/.config/teams-focus/focus.lua").start()
    end)
    if ok then
        teamsFocus = result
    else
        print("Teams Focus failed to load: " .. tostring(result))
    end
end

dellKVM = dofile(os.getenv("HOME") .. "/.config/dell-kvm/switch.lua").start()
