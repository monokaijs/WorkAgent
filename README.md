# WorkAgent

WorkAgent connects the original Codex App Server and Claude Code to WorkOS. Both agents run inside the device's Linux environment. Model requests go to the selected provider. No companion computer is required.

## Install on WorkOS

Select **WorkAgent** during setup, or open **Start → WorkAgent → Install WorkAgent** later. Choose a local folder, select a provider, then start a session. Linux and the selected provider CLI install on first use. Open **Sign in** to continue in WorkOS Browser. In Claude Code, wait for **Tools connected** before sending the first task. Provider availability and subscription support depend on the CLI and account. This integration is in preview.

A session can edit files, run commands and operate a signed-in desktop. The provider may receive screenshots, files, web content and command output. Standard mode asks before each WorkOS shell invocation. Full Access permits unattended commands for one session. Shell access reaches the shared Linux environment and WorkOS Home. Use trusted projects. Stop ends control and leaves local sign-in and history intact.

## Chats

Open the sidebar to see recent chats on this device. Choose All, Codex or Claude. Opening a chat requests a new desktop grant in its original folder. The local index uses short prompt titles and provider session IDs. Provider history stays with the original CLI. Earlier Claude sessions can be opened with Resume and join the index on the next prompt.

Codex uses the app server’s paged turn history. Claude Code uses its own terminal and sends the session ID and a short prompt title to WorkAgent through a local UserPromptSubmit hook.

## Desktop control

The [WorkOS Control skill](skills/workos-control/SKILL.md) ships in every release. WorkAgent supplies it to Codex through developer instructions and Claude Code through its appended system prompt. No separate skill installation is needed. A copy of the skill alone cannot grant access.

Try “Open Browser, find my local preview tab, enter Mint in the search field and report the result.” The agent can list apps and windows, take a screenshot, click or drag using its pixel coordinates, type and verify the result. It can also edit project files and monitor Linux jobs. Use **Full Access** for direct Terminal or Code input. Finish sign-in yourself in WorkOS Browser. Private tabs, protected prompts, WorkAgent and other iOS apps are off limits.

## Project layout

- **WorkAgentKit** is the Swift package linked into the signed WorkOS application. It implements Codex's JSON protocol, Claude Code launch configuration, authenticated loopback MCP, sign-in handoff and the tool interface. The host implements `AgentChannel` and `AgentHost` for PTYs, desktop access and user approvals. A session's MCP token must stay local.
- **Runtime/agent.json** supplies the installable provider profiles and tool descriptions. The packager uses the skill body for the release instructions. WorkOS verifies the size and SHA-256 of [WorkAgent-v1.zip](https://github.com/monokaijs/WorkAgent/releases/latest/download/WorkAgent-v1.zip), validates its schema, caches it for offline startup and checks for compatible updates. Changing the profile cannot add tool APIs or grant permissions.
- The native WorkOS window provides Codex chat and Claude Code's terminal. Neither the host OS source nor provider binaries or credentials are distributed here.

## Develop and release

Use Xcode 26 or newer and Python 3. Run `swift test --disable-automatic-resolution` and `python3 scripts/package.py`. Tests exercise profile validation, command construction and the browser handoff without provider credentials.

Increment `VERSION` and push to main. GitHub Actions tests the package and publishes the verified archive to a stable `vMAJOR.MINOR.PATCH` release. Existing releases are never replaced. The asset suffix identifies the compatible profile format. Native changes also require updating the WorkOS Swift package pin and rebuilding WorkOS. Test provider upgrades with real guest processes before shipping.

Codex uses experimental dynamic tools and an empty execution environment. Claude Code uses a pinned JavaScript version with the host's JITless runtime. Claude loads the ten WorkOS tools up front with [tool search disabled](https://code.claude.com/docs/en/mcp#configure-tool-search). Local actions go through the host tools. Both integrations are in preview. The embedded Claude Code terminal and native Codex client have both completed live simulator tasks. Codex uses the CLI's built-in HTTPS streaming transport with OpenAI account authentication. WorkAgent sets TLS groups X25519 and P-256 for that process because the default handshake failed in the guest. Certificate verification remains enabled. Recheck these settings on CLI and guest upgrades.
