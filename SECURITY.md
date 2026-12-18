# Security and privacy

SeaDive can operate the currently signed-in Mac. Stay nearby while it works. Start with the two [sample apps](mac/README.md#mac-permissions-and-controls) and a non-sensitive desktop. **Act** runs supported actions automatically. A model may choose an incorrect action or trust misleading content on a page. A transcript, checklist or successful model review cannot guarantee the outcome.

## Control the session

- In **Act**, nearby speech can trigger actions without a wake phrase. **Microphone** and local screen preview start by default once permissions are granted. Use the menu gear to change the launch preferences.
- **Mute** stops microphone input and discards speech still being recognized. Already submitted tasks and follow-ups can continue. Say “stop” while listening or click **Cancel task** to cancel them. An action already delivered to another app may still take effect.
- **Stop session** or **Stop all** ends active work and inputs, clears working context and stops the overlays. Searchable history has its own deletion controls. **Quit** exits the app. Use macOS System Settings to revoke permissions.
- For private conversations turn off the mic. To prevent model-driven desktop actions switch out of **Act**. Stop repeated screen descriptions separately. To avoid sending app data to a remote provider, keep the model, decision service and speech endpoint local or turn them off.

## What data goes where

| Feature | Data flow |
| --- | --- |
| Speech recognition | Apple's on-device Speech framework receives microphone buffers. SeaDive does not save microphone recordings or send them to a model. In model mode, recognized text, including some incomplete phrases, can be sent to the selected task model for intent screening. Speech from people nearby may be included. |
| Tasks and updates | The task model can receive typed or spoken requests, corrections, a plan, recent conversation, app names, visible controls and positions, field states, copied source excerpts, action history and verified text entries. The step that interprets a correction uses the active request, plan, status and new words. |
| Window images | A visual step can send a snapshot of the target window and recognized text to the task model. This can happen even when repeated descriptions are off. The app tries to exclude protected fields and ambiguous captures. Images can still contain private data. The list used to resolve a window behind another one stays local. |
| Screen descriptions | A separate opt-in sends repeated silent clips of the main display, the observation prompt and optionally a detail frame to a compatible video endpoint. Other apps and notifications can be visible. The encoder uses a temporary file and attempts to remove it when finished. An unexpected process exit may interrupt cleanup. |
| Jev | When enabled, the decision service receives a problem category and flags for a partial control map, an image being present and a retry. The recovery request includes the decision model ID and fixed instructions. It contains no transcript, control labels, screenshot or copied source text. |
| Spoken replies | Off by default. When enabled, reply text, speech model and voice choice go to the selected speech endpoint. Playback pauses microphone recognition. |
| Local commands | Local commands may launch apps, open websites, change local state or save a requested screenshot. Their destinations and any apps or sites operated by the agent can receive information independently. |

Use trusted servers. Each provider controls its own logging, retention and billing. An OpenAI-compatible URL can point to an independent operator. A local gateway could forward requests elsewhere.

## Credentials and settings

- Task API keys use macOS Keychain, scoped to the normalized API endpoint, including its scheme, host, port and route. **Use task server** reuses that key for decisions on that server. Direct TypeSafe and separate gateway keys have independent Keychain entries. **Forget key** and **Forget Jev key** remove the selected entries. Imported key files remain on disk until you remove them.
- **ChatGPT plan** opens the provider sign-in page and receives a short-lived response on a loopback callback. The app uses PKCE, checks the response and stores account registrations and tokens in Keychain. **Sign out** attempts revocation and removes the local account. Check the provider's account controls if revocation fails.
- Model requests block redirects. Remote API keys require HTTPS. Plain HTTP with keys is allowed on loopback. An unkeyed HTTP service on a local network may still expose your data in transit. Use HTTPS for remote connections.
- Settings such as endpoint URLs, model IDs, the observation prompt, selected profile ID, launch preferences and tuning values are ordinary local preferences. Never paste secrets into those fields, URLs, task descriptions or screenshots.
- A running task can revise a draft it wrote into an empty document when it interprets a correction as a request to change that text. SeaDive rechecks the original app, window, text area and full previous value before writing. A matching retry can retain this reference in working memory. Avoid editing the document at the same time as the agent. A check and the resulting write are separate operations.
- **Live log** keeps up to 500 events in memory, including speech revisions and timestamps. The transcript view shows the latest available revision per phrase. **Clear** in Live log is separate from **Forget conversation**. Automatic redaction is best effort. Copying an event puts it on your clipboard. Inspect any export before sharing.

## Task memory

**Working context** holds up to 12 recent exchanges for 30 minutes of inactivity. The task model gets a shorter version of older turns. One interrupted task can retain source excerpts, verified writes, draft references and waiting instructions in RAM for a retry. Changing mode or connection, stopping the session and quitting clear this working state.

**Task memory** is a separate, searchable history of accepted model requests. A record can include user text, partial speech accepted as a request, timestamps, corrections, step titles, verification status, app name, prior outcomes and the final reply. It excludes microphone recordings, screenshots, the raw control map, draft handles, raw transfer buffers and rejected background speech. Replies and step titles can still contain sensitive information. Redaction is best effort.

- History defaults to **Until I quit**. Saving future tasks beyond quit is optional. Under a 7-day or 30-day policy, records expire based on their last update. SeaDive prunes them when opening the archive, waking, searching, writing or changing the policy. No cleanup process runs while the app is closed.
- SQLite stores an opaque task ID, a keyed connection identifier, a timestamp and an encrypted payload. Text and any local search vectors share the same [AES-GCM](https://developer.apple.com/documentation/cryptokit/aes/gcm) envelope. The separate 256-bit key is stored in the Mac login Keychain. Losing that key makes the saved records unreadable. The encrypted database is at `~/Library/Application Support/io.github.onlinegill.SeaDive/Task memory/Tasks.sqlite`.
- The provider, normalized endpoint and API key or selected ChatGPT account determine the history partition. Changing a model ID on the same connection keeps the partition. A different API key has separate history. Signing out or forgetting a provider key does not erase its partition.
- Searches run locally using text and, if available, [Apple’s English embeddings](https://developer.apple.com/documentation/naturallanguage/nlembedding/sentenceembedding%28for%3A%29). **Recall related tasks** is on by default. For a related request, the model can receive excerpts of up to four matches, including linked context, within a 7,500-byte JSON budget. Turn it off to reserve older history for explicit selection. The active task and recent conversation still go to the task model.
- **Forget task** deletes one record. **Forget conversation** removes records for the current conversation. **Erase all** and switching back to **Until I quit** clear saved tasks across connections after confirmation. Separate records can still quote earlier information. Erasure does not remove copies in the live log, other apps, clipboard, files, backups or provider logs.

## Report a problem

Use [GitHub private vulnerability reporting](https://github.com/onlinegill/sea-dive-mac/security/advisories/new) to report a security issue. Include the commit, macOS version, a minimal reproduction using fictional data and the observed impact. Keep private details out of public issues, screenshots and build logs. If you exposed a real credential, revoke it with the provider and replace it.
