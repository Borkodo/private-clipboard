# AskCode and GetCode

Ask questions from your other computer. Codex runs on the awake host computer and returns its final answer through this private github repo. The host reads its local GeoServer upgrade checkout; it cannot see live files on your other computer unless you include their text.

## Set up the other computer once

Use your existing clipboard clone and existing github authentication. In PowerShell:

```powershell
$r = Split-Path (Get-Module GithubClipboard).Path
git -C $r pull --ff-only origin main
& "$r\Setup-Code.ps1"
```

If the clipboard module is not loaded, set `$r` to the full path of your existing `private-clipboard` folder instead. The clone must be on `main`; do not run this from the separate GeoServer transfer checkout. If Git reports local changes or a conflict, stop and inspect them before retrying.

Setup loads the commands immediately and adds them to your PowerShell profile. You do not need to reopen PowerShell. It uses the same local password file as the clipboard: `%USERPROFILE%\.github-clipboard\password.txt`. The value must match the host. No Codex installation or Codex login is needed on the other computer.

## Daily use

```powershell
AskCode "Why would GeoServer return a 404 after deployment?"
GetCode
```

`GetCode` returns the final answer or says the question is queued, Codex is working, or the host is unavailable. You can call it repeatedly. One question can be pending at a time.

```powershell
AskCode                       # Type a question at the prompt and press Enter
AskCode -Clipboard            # Explicitly send the current clipboard text
AskCode -File .\question.txt   # Send a text file, including multiple lines
AskCode -New "New topic..."    # Start a fresh Codex conversation
GetCode -Wait                 # Wait for the answer (up to 30 minutes)
GetCode -Copy                 # Also copy a completed answer to the clipboard
GetCode | Set-Content .\answer.txt
```

Follow-up questions reuse the relay's own conversation. This is separate from the original Codex app conversation. Questions can contain up to 64 KiB of UTF-8 text; very long answers are truncated with a notice. `AskCode` never monitors typing or the clipboard in the background. For literal PowerShell characters in inline questions, use single quotes or `-File`.

## Host computer

Initial setup (already performed on the host for this project):

```powershell
.\Setup-Code.ps1 -Worker -Workspace C:\Users\bkosi\WorkProjects\SMAPS\upgrade-geoserver-3.0.2
```

Host controls:

```powershell
Get-CodeWorker       # Show the local worker process, if running
Start-CodeWorker     # Start the hidden listener; safe to repeat
Stop-CodeWorker      # Request a stop, including its current Codex job
```

The host needs Git authentication, an authenticated Codex CLI, internet access, and an awake Windows session. Closing the terminal is fine; rebooting or signing out stops the listener. Run `Start-CodeWorker` again after signing in. Closing a laptop lid or allowing Windows to sleep can interrupt requests. There is no automatic startup task.

The worker runs `codex exec` with a read-only sandbox, approval requests disabled, and user CLI configuration ignored. It explicitly selects the host's already configured `elevated` Windows sandbox (sandboxed commands themselves run without administrator privileges). A different host needs that sandbox set up first; see the [official Windows sandbox documentation](https://learn.chatgpt.com/docs/windows/windows-sandbox). It can inspect the host checkout and suggest commands or patches. This first version does not apply changes or deploy anything. Requests are passed as input text, never executed as PowerShell commands. Git polling does not invoke the model; each accepted question invokes Codex and uses the host account's normal limits.

## Storage and troubleshooting

The `codex-relay` branch holds separate encrypted `request.txt`, `response.txt`, and `worker.txt` records. Do not edit those records by hand. The existing clipboard file and GeoServer transfer branch are independent. Request IDs prevent a previous answer from being mistaken for a new one. The worker polls about every 10 seconds and publishes a heartbeat about once a minute. Git history retains older encrypted records.

Local configuration, session state, caches, and plaintext diagnostic logs stay outside the repo in `%USERPROFILE%\.github-code`. The password stays in the existing local clipboard password file. `config.json` records the remote, workspace, executable, and time limits; it contains no password.

- **No recent heartbeat:** check the host is awake, then run `Get-CodeWorker` / `Start-CodeWorker` there. A long network outage can also make the heartbeat stale.
- **No heartbeat after running an older `Test-GithubCode.ps1`:** that version could leave your PowerShell session pointed at a temporary test repository. In your clipboard clone on `main`, run `git pull --ff-only origin main`, then `.\Setup-Code.ps1` in the same window. This restores the real configuration and keyboard/clipboard functions without reopening PowerShell. Resend your question; a question sent into the temporary repository never reaches the host. Updated test scripts run in a separate process to prevent this.
- **Codex error:** on the host, run `codex login status` and inspect `.github-code\worker-errors.log`, `worker-stderr.log`, or `runs\<request-id>\stderr.log`. Send a new question after fixing it; use `-New` if its saved conversation is the problem.
- **Interrupted request:** restarting the worker reports an error instead of silently executing the question twice. Resend it after `GetCode` reports that error.
- **Timeout:** each question has a 30-minute execution limit. Ask a smaller question if it reaches that limit. A `GetCode -Wait` message saying to check again only ends the client wait; it does not cancel the request. `Test worker timed out` is a failure of the local synthetic test, not a timeout from the live Codex service.
- **Git or password error:** use the existing clipboard setup to verify this computer's github connection and shared password. Keep credentials out of remote URLs and messages.

For the GeoServer upgrade, ask the worker to consult `install/upgrade-3.0.2.txt`. Include protected-environment build output or error logs explicitly when they are needed for diagnosis; the host cannot query that environment.

`Test-GithubCode.ps1` is a developer test suite: it uses temporary local Git repositories and a fake Codex executable, including intentional error/timeout cases. It is not needed for setup and does not verify the connection between computers. To check that connection, send a short question with `AskCode`, then retrieve its answer with `GetCode`.
