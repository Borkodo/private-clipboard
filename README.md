# Private GitHub clipboard

Explicitly send and receive encrypted text using Git over HTTPS or SSH. Requires Windows PowerShell 5.1 or newer and Git. No clipboard polling or automatic sending takes place.

For remote Codex questions through separate encrypted files, see [AskCode and GetCode](CODE-RELAY.md).

## First use on each computer

The private GitHub repository must already exist. Both computers need read/write access to send in both directions. Choose the permitted connection method below. They can use different methods: for example, SSH on one computer and HTTPS on the other.

### HTTPS with device sign-in

This uses ordinary HTTPS, including when SSH connections on ports 22 and 443 are unavailable. The browser and Git may use different proxy/certificate settings, so successful website access does not guarantee Git connectivity.

Modern Git for Windows includes Git Credential Manager (GCM). On the computer that needs access, run:

```powershell
git credential-manager github login --device --username Borkodo
```

Keep that command running. It displays a short code and a verification URL. On a computer where you can sign into GitHub as Borkodo, open the displayed GitHub URL (normally https://github.com/login/device), enter that code, and review/approve the Git Credential Manager authorization. You do not need to manually transfer a password or access token between computers. The waiting computer receives and stores an OAuth credential, normally in Windows Credential Manager.

This is account-level OAuth authorization, unlike a deploy key restricted to this repository. To restrict HTTPS access to just `private-clipboard`, use a fine-grained personal access token for that repository with Contents read/write and an expiration instead. Enter it through the credential prompt, not in a remote URL, script, or commit.

After sign-in succeeds:

```powershell
git clone https://github.com/Borkodo/private-clipboard.git
```

If Git Credential Manager or the `github login` command is unavailable, check `git --version` and `git credential-manager --version`; an approved Git/GCM installation or another HTTPS credential method is needed. If Git reports a proxy/certificate error, use the organization's configured proxy and certificate trust; keep TLS verification enabled.

For an existing clipboard clone that uses SSH, switch just that clone:

```powershell
git -C private-clipboard remote set-url origin https://github.com/Borkodo/private-clipboard.git
```

### SSH with a registered key

Register that computer's SSH public key with GitHub, either as an account key or as a write-enabled deploy key for this repository. Keep its private key on that computer.

```powershell
git clone git@github.com:Borkodo/private-clipboard.git
```

### Save a password and load commands automatically

```powershell
cd private-clipboard
.\Setup.ps1
```

Setup imports the commands into the current session, adds a managed block to your user-level PowerShell profile, and opens this local file in Notepad:

```text
%USERPROFILE%\.github-clipboard\password.txt
```

Put your shared clipboard encryption password on one line, then save. Use the same value on both computers. This is a plaintext file on each computer, outside the Git repository. Anyone who can read the file can read the password. The password is not copied into the profile or uploaded to GitHub.

Every send or receive rereads the file, so editing it takes effect immediately in an already initialized session. New PowerShell windows load the commands automatically through `$PROFILE.CurrentUserAllHosts`. Setup also records the current Git installation directory for sessions where Git is missing from PATH. It preserves unrelated profile content and any existing password file; running setup again updates its own profile block. Run setup in each PowerShell edition you use, such as Windows PowerShell and PowerShell 7, since they have separate profiles.

To edit the value later:

```powershell
notepad "$env:USERPROFILE\.github-clipboard\password.txt"
```

Changing the password does not re-encrypt older Git history. After changing it on both computers, send a new message before receiving with the new password.

### Optional session-only setup

For a password that lasts only in the current session:

```powershell
Import-Module .\GitHubClipboard.psm1
Initialize-GithubClipboard
Set-GithubClipboardKey
```

An SSH key passphrase and GitHub authentication credentials are separate from this shared encryption password.

If your existing `SendClipLocal` / `GetClipLocal` setup already defines the shared `$Global:PasteKey`, you can reuse it without printing or copying it into this repository:

```powershell
Set-GithubClipboardKey -UseExistingPasteKey
```

## Send and receive

```powershell
SendClipGithub  # Encrypt the current clipboard, commit clipboard.txt, and push.
GetClipGithub   # Fetch, authenticate/decrypt, copy to clipboard, and return text.
```

The receiving command prints the text, matching `GetClipLocal`. Use `GetClipGithub | Out-Null` to copy without printing. For explicit text or use without changing the clipboard:

```powershell
SendClipGithub -Text 'Example text'
$received = GetClipGithub -AsText
```

With persistent setup, the profile loads the commands automatically. The session-only alternative needs import, initialization, and key setup in each new window. Existing `SendClipLocal` and `GetClipLocal` functions are unchanged. The preferred command names are `SendClipGithub` and `GetClipGithub`; PowerShell also accepts the previous capitalization because command names are case-insensitive. To initialize a different clone for session-only use:

```powershell
Initialize-GithubClipboard -RepositoryPath 'D:\Tools\private-clipboard'
```

## Behavior and limits

- `clipboard.txt` contains an encrypted envelope. The module uses the existing helpers' construction: PBKDF2-HMAC-SHA256 (200,000 iterations), AES-256-CBC, and HMAC-SHA256 verified before decryption. The file format has its own `PSENC1:` marker.
- Supports text up to 1 MiB in UTF-8, preserving multiline text and Unicode. Images and files are not transferred.
- This is one shared slot: the latest successful send is what either computer receives. Coordinate sends; there are no separate inboxes or delivery acknowledgments.
- Git preserves old encrypted versions. Overwriting/deleting the current file does not erase prior messages from history or other clones. Use a strong shared passphrase; this is not an expiring paste service.
- GitHub still sees the repository contents, encrypted payload size, and commit timing. Private repository visibility does not authorize transferring work data to a personal account. Use only where that transfer and network route are permitted.
- Sending requires a clean clone on the configured branch (default `main`). It fast-forwards before sending and uses ordinary pushes, never a force-push or automatic conflict resolution. Clipboard commits use the local label `Clipboard Relay <clipboard@localhost>`; the configured SSH or HTTPS credentials control actual GitHub access.
- A failed push leaves the encrypted commit locally. If it was a temporary connection error, inspect `git status` and retry `git push origin main`. If Git reports divergent history or a rejected non-fast-forward update, stop and reconcile the two sends before continuing. Receiving can still fetch the last successful remote message.
- A receive failure leaves your clipboard unchanged. Before the first send, there is no remote `clipboard.txt` to receive.
- SSH handles Git reads/writes. It does not create GitHub repositories, sign into the website, or authenticate GitHub REST API calls. Initial repository/key setup needs an existing authenticated GitHub session or API credential. A key protected by a passphrase may prompt unless loaded into an SSH agent.

## Verification

```powershell
powershell -NoProfile -File .\Test-GitHubClipboard.ps1
```

The tests use a temporary local bare Git repository, two local clones, and synthetic profile/password files. They cover saved-key startup in a fresh PowerShell process and live password edits as well as encrypted transfers. They never read or write your actual clipboard, modify your real profile/password, or connect to GitHub. Temporary test data is retained under the printed temporary directory for inspection.
