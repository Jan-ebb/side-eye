# Side Eye

Side Eye is a macOS menu bar app that puts your agent chats from Codex, Claude Code, Cursor, Grok Bot and Antigravity in one list at the edge of your screen. It shows which agents need you, which have finished and which are still working, and one key takes you to the right chat.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/inbox-dark.png">
  <img src="docs/inbox.png" width="402" alt="Side Eye’s Inbox, with chats grouped under Needs you, Review and Working">
</picture>

## Install

Side Eye needs macOS 14 or later and runs on Apple silicon and Intel. Paste this into Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/Jan-ebb/side-eye/main/install.sh | bash
```

It downloads the newest release, checks it against the SHA-256 published with it, puts Side Eye.app in Applications and opens it. [The script](install.sh) is short if you want to read it first.

Use this command and not the zip on the Releases page. A browser marks every file it downloads, and macOS refuses to open a marked app unless Apple has reviewed it, which it has not done for Side Eye. `curl` adds no such mark.

To build it yourself instead, install Xcode or its command-line tools and run:

```sh
git clone https://github.com/Jan-ebb/side-eye.git
cd side-eye
./Scripts/package.sh "/Applications/Side Eye.app"
open "/Applications/Side Eye.app"
```

A copy you build this way gets its summaries a little differently; see [Build and check](#build-and-check).

### Updates

Once a day Side Eye asks GitHub which release is the newest. When there is a newer one, a note at the top of the sidebar and **Settings → General** offer it with an **Update** button.

- **What Update does.** It runs the copy of the install script that came inside the app. The script downloads that release, checks it against its published SHA-256, puts it in place of the copy you are running and reopens Side Eye. If it can’t, the copy you have stays and reopens.
- **What the check sends.** One request for an address on github.com. It carries no chat text, no settings and no identifier. The first check comes a day after Side Eye first runs.
- **Checking now.** Choose **Check for Updates** from the three dots in the sidebar or from the menu bar icon. Side Eye asks at once and says what it found.
- **Turning it off.** Switch off **Check for updates** under **Settings → General** and Side Eye never asks by itself. Running the install command again updates it by hand.

## First run

Side Eye has no Dock icon. It lives in the menu bar and as a small pill on the right edge of your screen. The first time you open it, a welcome window shows which apps it found, how to open the sidebar and what its three statuses mean. It comes back at each launch until you close it, and you can reopen it any time from the menu bar icon under **Welcome to Side Eye**.

- Hover the pill, or press ⌃⌥Space from any app, to open the sidebar.
- To quit, click the three dots in the sidebar and choose **Quit Side Eye**. The menu bar icon has it too.
- Side Eye opens at login from its first launch, so it is back after a restart. Untick **Open Side Eye at login** in the welcome window, or turn off **Open at login** in Settings, to stop that.
- Side Eye needs no permissions to start. Opening a Claude Code chat that runs in a terminal asks for Automation access so Side Eye can switch to the right tab; releases are signed with Side Eye’s own certificate, so macOS keeps that answer after an update. Opening the exact chat in Antigravity takes Accessibility access, which Side Eye offers only if you use Antigravity and asks for only when you press **Allow…**; the same goes for updates.
- [Summaries](#summaries) are optional. The welcome window and **Settings → General** offer to download the model for them, Qwen3.5-2B, 1.1 GB, once.
- If the Inbox is empty, it says why: no supported app was found, or none has a chat yet.
- **Settings → Apps** shows how many chats the last scan found for each app.

## Privacy

Side Eye reads each app’s local files on your Mac to list its chats and to show its [usage](#usage). None of that leaves your Mac: Side Eye has no account and collects no analytics. By itself it goes online for two things only. Once a day it asks GitHub which release is the newest, a request that carries nothing about you or your chats and that you can [turn off](#updates). And it downloads the summary model, only when you press **Install**. Summaries then run on that model on your Mac through a private socket, so no chat text leaves it.

[Codex briefs](#codex-briefs) are the one exception, and only if you switch them on under **Settings → General**. They are written by the Codex CLI you already use, which sends excerpts of each chat to OpenAI under your own Codex sign-in, as Codex does with your own prompts. Side Eye starts it with your Codex settings ignored, read-only and with its tools off, and Codex keeps no session of it.

Three more requests happen only if you switch them on, each with its own **Show usage** switch under **Settings → Apps**. All three are off until you turn them on, and turning one off stops it and forgets what it fetched. Each asks when you open the Usage tab and its last answer is over a minute old (ten seconds for Antigravity, which answers from your Mac), when you press R there, and every 15 minutes while it is on. None sends chat text, and no token is ever written to disk or to a log.

- **Claude Code.** Side Eye reads Claude Code’s sign-in from the macOS Keychain item `Claude Code-credentials` with macOS’s `security` tool, the way Claude Code itself reads it, and only once you switch this on. That item always lets the `security` tool in, so macOS does not ask. Read any other way, macOS asked again each time Claude Code renewed its sign-in. It sends that sign-in, and nothing else about you, in one request to `https://api.anthropic.com/api/oauth/usage`, the address Claude Code’s own `/usage` reads. Anthropic answers with your plan’s usage. The sign-in stays in Side Eye’s memory until you quit or switch the fetch off, and is read again only if Anthropic refuses it.
- **Cursor.** Cursor keeps its sign-in in its settings database, encrypted with a key in the Keychain item `Cursor Safe Storage`; macOS asks you before Side Eye can read that key. **Always Allow** lasts until Side Eye is updated: for an app without an Apple developer account, macOS ties that answer to the exact build, so it asks once more after each update. Side Eye decrypts the sign-in in memory and sends it in two requests to Cursor’s server, `https://api2.cursor.sh` or whichever Cursor server Cursor itself saved: one asking for the current billing period’s usage, one for your credit grants. The key is not kept; the sign-in stays in memory as for Claude Code.
- **Antigravity.** Side Eye asks Antigravity’s own server, which runs on your Mac at `127.0.0.1`, for your plan and quota, with the local token Antigravity writes for its window in `~/.gemini/antigravity/daemon`. Side Eye itself contacts nothing outside your Mac for this. Antigravity answers from what it last heard from Google, and may ask Google for your plan as it does for its own window.

## The sidebar

Hover the pill to grow it into the sidebar, and move away to shrink it back. Opening it with ⌃⌥Space shows it instantly. Drag the pill up or down to dock it at a different height; Side Eye saves its position on each display. It uses native Force Touch feedback on reveal and after a drag settles, and its animations follow the system Reduce Motion setting.

The sidebar has three lists: **Inbox**, **Favorites** and **Later**. Each tab shows how many chats it lists, and the active tab stays selected between openings.

It opens with one line per chat. Press **D** or use the preview button to add a preview under every chat: its latest [summary](#summaries), or where it runs until a summary exists. Press **D** again to hide them all. Side Eye remembers your choice.

Open Settings from the three dots in the sidebar or from the Side Eye menu bar icon. Both menus also have **Quit Side Eye**.

### Statuses

Every chat has one status, always written in words: on the group headers in the Inbox, and on each row in Favorites, Later, search results and ⌘K.

- **Needs you**: a decision or answer is pending. That covers a request made in the middle of a run, such as an approval or a question dialog, in every app. For Claude Code chats in the Claude app it also covers a reply that ends with a question for you: the reply shows under Review when it finishes and moves to Needs you a moment later, once Claude has noted that it is waiting on you.
- **Review**: the agent has handed work back. Unread ones are new.
- **Working**: the app reports a turn in progress.
- **Idle**: the app has reported no new update or request. **Inactive** marks an idle chat with eight hours without reported activity.

A row can also say **Read**: you opened the update in Side Eye, marked it read, or its app marked it read. A read reply stays under Review, dimmed, until you archive it.

### Inbox

The Inbox is where you triage. It groups chats by status, **Needs you**, **Review** and **Working**, each newest first, with a tinted header that stays pinned while you scroll. When nothing needs you, the list says so at the top.

- Titles come in two styles: bold with a dot when there is something new for you, plain otherwise. Reading a chat only makes its row plain. It never moves it.
- A chat moves only when its agent asks, finishes or starts a turn, or when you archive it or move it to Later.
- The Review header says how many replies are unread and offers **Archive N read chats** (⇧E) for the rest.
- Idle chats stay out of the Inbox. Search and ⌘K still find them, and new activity brings them back.
- Row numbers follow the displayed order. Review rows show the age of their last completion, other rows the age of their latest reported activity. Hover a row to see its status, the full local date and time, and its summary when there is one.

### Favorites

Favorites is the lasting list of chats you keep coming back to. Favorite a chat with F, the star that replaces its time on hover, ⌘K or the right-click menu. It keeps its place in the Inbox, and Favorites lists it in the order you added it until you unfavorite it, even after you archive it or its app stops reporting it. Favorites holds up to 30 chats.

### Later

Later is one list ordered by when chats come back, soonest first. Press L to move a chat there, or H to give it a return time: in an hour, this evening, tomorrow morning or next week. A chat with a return time shows it beside an alarm, and one saved without a time keeps its usual timestamp.

Chats in Later stay out of the pill’s count and out of nudges. A chat leaves Later when you move it back, when its return time comes, or when its agent does something new: finishes a turn, starts one or asks for input. One you moved to Later while its agent was working comes back when that run ends.

### Archive

Press E to archive the selected chat, and Z to undo. To browse archived chats, choose **Show Archive** from the Side Eye menu bar icon or **Go to Archive** in ⌘K, and press R there to restore one. A search from the Inbox and ⌘K find archived chats too: they come after every chat that is still active, are marked **Archived**, and can be opened, or restored from the right-click menu.

An archived chat comes back by itself, unread, when its agent finishes a new turn, starts one or asks for input, so long-lived chats such as Cursor projects never hide new work. A chat you archive while its agent is still working comes back when that run ends.

### Search all chats

Press **/** in the Inbox or cockpit, or **⌘K** in the sidebar or board. Type part of a title, app name, folder or repository. You can combine words, such as `codex harbor`. Press **Return** to open a **History** result in its app. The board still takes you to the card for a current chat.

- **What you can find.** Side Eye looks through the chat lists that enabled apps keep on this Mac, including locally available archives. There’s no age or chat-count limit on this lookup. Current and saved matches appear first. Additional matches appear under **History** or carry that label, with closer title matches first and newer chats breaking ties. Favorites, Later and Archive still search just their own lists. The board’s **/** still filters its cards.
- **What stays local.** The first words you type start a background lookup. Side Eye reuses the list in memory for a minute between searches. It matches chat details, without indexing entire conversations. Where Claude Code has no current index, Side Eye reads up to the first 32 KiB and last 8 KiB of a project transcript for its folder, title or first request. Searching creates no briefs, summaries, Inbox items or nudges.
- **What can open.** Codex includes interactive CLI threads. For a closed Claude Code terminal chat, Return runs `claude --resume` in Terminal. This needs the CLI, the original folder and macOS Automation access. Antigravity can jump directly only when the chat is still in its sidebar and Accessibility is allowed. Chats an app has removed from its local files may be unavailable.

### Nudges and the pill

A newly completed turn or input request produces a quiet nudge at the screen edge, and the pill shows the number of chats that still need attention. Pending input requests count until they’re resolved or archived, even after you read them.

Right-click a chat in the sidebar and toggle **Notify when finished**, or select it and search for **notify** in ⌘K. Side Eye remembers the choice for that chat. A crossed-out bell means completions stay quiet. You still see unread replies under Review, and requests for input still nudge you. **Settings → General → Nudge me about chats** controls all chat nudges.

By default, an Antigravity review finishes quietly only when Side Eye can trace its command-line run to another agent, such as Claude Code or Codex. Interactive chats and commands you run yourself still notify you. A new prompt in the same chat gets a fresh check.

While Antigravity is enabled, Side Eye watches for new chat locks and changes to Antigravity’s local CLI chat list. This lets it check the launcher while a short job is running, even if the job finishes between sidebar updates. It matches the open lock to the process and remembers the chat ID and prompt time locally. The check uses no command arguments or message text. If the process has already exited before Side Eye can identify it, you still get a completion alert.

### Keys

Single keys act on the list while the sidebar is open. Letters are commands, so typing only searches after / or inside ⌘K. The next chat to act on is selected when the sidebar opens, a new input request first, then an unread reply, so Return opens it. The bar under the list shows the keys that list is for, and offers Z after you archive a chat or move it to Later.

| Key | Action |
| --- | --- |
| ↑ / ↓, or K / J | Move up or down. They work as soon as the sidebar opens, including on hover. The pointer selects too: the row under it is the selected one, so the keys and the buttons in the bar act on it. |
| ⇧↑ / ⇧↓, or ⇧K / ⇧J | Mark several chats in a row. E then archives all of them and L moves all of them to Later, as one step that Z undoes. Esc drops the marks. A Shift-click marks up to the clicked row. |
| Return | Open the selected chat. |
| 1–9 | Open rows 1–9 from top to bottom. |
| 0 | Jump to any numbered row. Type the number, then press Return. |
| ⌥↑ / ⌥↓ | Jump to the previous or next group. |
| Tab / ⇧Tab | Switch between Inbox, Favorites and Later. |
| / | From the Inbox, [search all chats](#search-all-chats), including Later, Archive and older chats. In Favorites, Later and Archive, search that list. Return opens the selected match. |
| ⌘K | Open the command palette. Type a chat’s name to find it across all local history, or a command to run it. Each command shows its key. |
| D | Show or hide previews. |
| C | Grow the sidebar into the [cockpit](#cockpit), keeping the selected chat. |
| E, or Delete | Archive the selected chat. Favorites keeps its chats, so archive from the Inbox or Later. |
| ⇧E | Archive every reply you have already read, in one step. |
| R | In Archive, restore the selected chat to the Inbox. |
| L | Move the selected chat to Later, or back to the Inbox from the Later list. |
| H | Later until a time. The chat comes back by itself, marked unread. |
| F | Favorite the selected chat, or unfavorite it. P works too. |
| ⌘U | Mark as read or unread. |
| Z | Undo the last move. ⌘Z works too. |
| Esc | Leave search, drop the marks, or close the sidebar. |
| ⌘, | Open Settings. |

These work from any app. If another app already uses one, **Settings → Shortcuts** says so.

| Shortcut | Action |
| --- | --- |
| ⌃⌥Space | Open or close the sidebar. |
| ⌃⌥C | Open or close the [cockpit](#cockpit). |
| ⌃⌥K | Open the command palette. |
| ⌃⌥↵ | Open the next chat that needs you. |
| ⌃⌥1–9 | Open the chat in that row. |
| ⌃⌥0 | Jump to any row by number. |
| ⌃⌥D | Show or hide previews. |
| ⌃⌥A | Archive the selected chat. With the sidebar closed, archive the chat you last opened from it. |

### Cockpit

The cockpit is the sidebar grown to half the screen: every current chat, grouped by the project it belongs to, with the selected chat in detail beside the list. Press ⌃⌥C from any app, C in the sidebar, or choose **Open Cockpit** from the menu bar icon. It opens at once, on the chat that needs you most, and goes away with Esc, a click outside it, or when you open a chat.

- **Groups.** Grouped by project, the default, a project with something that needs you comes first, then the one with the most recent activity. Each header counts what its chats ask of you, such as 1 needs you · 2 working. G or Tab switches to grouping by status or by app, and Side Eye remembers the choice.
- **Projects.** A project is a product, company or undertaking, across apps and folders: folders `orbit-app` and `orbit-site`, a repository owned by the Orbit organization on GitHub, a Cursor chat about Orbit's onboarding and a Grok Bot chat drafting Orbit's investor update all go under Orbit. A folder settles its own project: by its name, by a first word it shares with another folder, or by the GitHub owner of its repository. With summaries on, the summary model sorts the chats that have no folder, such as most Grok Bot chats, into those projects or names a new one, from each chat's app, title and summary. It is asked only about chats it has not sorted, a batch at a time, and Side Eye remembers its answers in `~/Library/Application Support/Side Eye/Projects.json`, so the cockpit groups at once. A new chat without a folder sits under its app, marked **no project yet**, until the model has answered, usually within a second; a renamed one is sorted again. Without summaries, such chats group under their app.
- **What it lists.** Every chat in the Inbox, plus idle ones, dimmed, so a project shows all its current work. Chats in Later, archived chats and chats inactive for eight hours stay out.
- **Detail.** The selected chat's [Codex brief](#codex-briefs) when briefs are on, or its summary, then what is waiting on you, what you last asked and the agent's latest reply or progress. Side Eye reads these from the app's local files in the background, the selected chat first, so moving through the list never waits. The request and reply come from transcripts, which Side Eye reads only with summaries on.

| Key | Action |
| --- | --- |
| ↑ / ↓, or J / K | Move up or down. |
| ⌥↑ / ⌥↓ | Jump to the previous or next group. |
| Return, or O | Open the selected chat. |
| 1–9 | Open rows 1–9. ⌃⌥1–9 do the same from any app while the cockpit is open. |
| G, or Tab | Group by project, status or app. ⇧G and ⇧Tab go back. |
| / | Search the groups and [local history](#search-all-chats). Return opens the selected match. Esc leaves search. |
| Space / ⇧Space | Scroll the detail down or up, one part at a time. |
| E, or Delete | Archive the selected chat. L moves it to Later, F favorites it, ⌘U marks it read or unread, Z undoes. |
| R | Have Codex brief the selected chat again now. |
| C | Back to the sidebar, with the same chat selected. |
| B | Open the [board](#board) in place of the cockpit. |
| Esc | Close the cockpit. |

#### Codex briefs

A brief says what a chat is, where it stands and what that means for you, so a glance at the cockpit is enough to remember a chat you left an hour ago. Switch on **Brief chats with Codex** under **Settings → General**; it needs the [Codex CLI](https://github.com/openai/codex) on your Mac and signed in.

- **What it says.** A one-line headline, which also replaces the summary under the chat in the list, then three parts at the top of the detail: **The story**, what the chat is about and what has been done in it so far; **Right now**, what the agent is doing, waits for or has finished; and **So what**, why it matters and what you should do next, or that nothing is needed. With the same answer Codex writes the verdict and notes that the Board’s [list](#the-list) shows.
- **How it grows.** Codex gets the previous brief with each new turn and rewrites it, so the story covers the whole chat, not just the last reply. For Codex and Claude Code chats it also sees up to ten of your earlier requests and the agent’s last three replies before the latest one.
- **When it updates.** When a chat finishes a turn or asks for you, even with the cockpit closed, and every four minutes at most while an agent works. Opening the cockpit or the Board briefs every current chat that has none yet, or an older one without a verdict. Codex takes half a minute or so per brief, two at a time, the selected chat first, and at most 60 an hour. Until a new one arrives, the old brief stays, marked as being of an earlier turn.
- **What it costs.** Each brief is one request of about 14,500 tokens to `gpt-6-luna` at low effort, counted against your Codex plan. Briefs are kept in `~/Library/Application Support/Side Eye/Briefs.json`.

### Board

Click **Board** at the top of the sidebar, press **B** in the sidebar or cockpit, or press **⌃⌥B** from any app. **Open Board** is also in the Side Eye menu. It shows your current chats in one of two views, and **V** switches between them: **[List](#the-list)**, which you read in seconds and open as far as you need, or **Columns**, a live column each for **Working**, **Needs you**, **Review** and **Idle**. With [Codex briefs](#codex-briefs) on, the Board opens as a list the first time. After that it opens in the view you used last.

#### The list

Every chat is an icon and one short verdict, such as **Pushed, not merged**, grouped by project. The icon in front says what is going on, and the one at the end which app the chat is in:

| Icon | Status | When |
| --- | --- | --- |
| Orange disc with **!** | Needs you | Its app says so, or its notes have a point only you can settle and the agent isn’t working. No other status is orange. |
| Triangle with **!** | To check | The agent has stopped and left something to look out for. |
| Green disc with a tick | New | A reply you haven’t read, with nothing open. |
| Turning blue ring | Working | The agent is at it. What it has open is its business until it is done. |
| Small grey tick | Seen | Nothing new since you last looked. |

- **How much you see.** **←** and **→** step every chat through **Verdict**, **One line** and **Full**, and the same three are at the top right. Chats you have seen keep to their verdict in One line. The chat you are on stays where it is on screen while the rest changes. Full has what the chat is about, then what needs you, what to look out for and what was done, each with its icon, and whether it was pushed. If the work has numbers to compare or parts still missing, it draws them as bars or a checklist.
- **Read one chat.** **Space** opens just the chat you are on, and closes it again. A click opens it a step at a time. ↓ opens the next chat as far, so you can read on.
- **What is going on.** The top of the list counts the chats of each status. Click a count to see only those, and again for all of them. The icon beside a project is that of its most pressing chat. Side Eye decides the status, not Codex, and each project lists its chats in the order of the table.
- **What needs you.** **⇧N** leaves only the chats that wait for you, each with the one fact to know and the answers that would settle it. An answer is copied and its chat opens, where you paste it: no agent app takes a reply from outside.
- **What it can’t vouch for.** Codex writes the verdicts and notes. Side Eye drops any point, answer or picture with a number that isn’t in what Codex was given, and shows notes only while they are about the chat’s current turn. A wrong word can still get through, so open the chat before you act on something big.
- **Without notes.** A chat Codex hasn’t read yet shows its own summary, or just its name. The bar at the bottom says how many it is still reading.

Side Eye remembers how much you see, and always opens with every chat in the list.

#### Columns

- **Projects.** The list uses the same projects and attention order as the cockpit. **All projects** groups cards by project in each column. Pick a project to see its chats across all four states. Chats without a project appear under their app.
- **Cards.** The title tells you what the conversation is about. A single update highlights the work underway, a decision you need to make, or the latest result. Side Eye uses a current Codex brief or local summary and skips generic completion messages. When there’s no useful update, the column tells you the state. The app icon and time sit below the text. A dot marks unread replies.
- **Detail.** The card in focus shows the same detail as in the cockpit beside the columns. Space hides it and shows it again, and the board remembers which. Narrow windows scroll the columns sideways.
- **An app while it is open.** While the board is open Side Eye has a Dock icon and a place in ⌘Tab, and ⌃⌘F or the green button makes it full screen. Closing the board makes Side Eye a menu-bar app again. If the board is open when Side Eye quits, it opens again, full screen if it was, the next time Side Eye starts.
- **Live.** In both views, while the board can be seen, working chats get fresh summaries as they would in the open sidebar, and with Codex briefs on, every current chat is briefed as it changes. Behind other windows or minimized, it stops asking for them.

#### Board keys

**⌘K** searches for commands, projects and chats across the whole Board. Return on a project goes to it, and Return on a current chat goes to its card. ⌘Return opens the chat in its app. Return on a [History](#search-all-chats) result opens it directly in its app. **?** shows the keyboard shortcuts of the view you are in.

These keys fit the view:

| Key | In the list | In Columns |
| --- | --- | --- |
| ← / → | Less or more of every chat: Verdict, One line, Full. | Move to the next column that has cards, at about the same height. |
| 1–9 | Go to a project. | 1–4 go to Working, Needs you, Review or Idle. |
| ⇧N | Only the chats that need you, or all of them again. | |
| ⇧1–⇧4 | | Hide a column or show it again. |
| Space | Open the chat you are on all the way, or close it. | Show or hide the detail. PgDn / PgUp scroll it. |
| 0 | | Show all projects. |

These do the same in both:

| Key | Action |
| --- | --- |
| V | Switch between List and Columns, with the same chat selected. |
| ↑ / ↓, or J / K | Move up or down. ⌥↑ / ⌥↓ go to the top or bottom of the list or column. |
| [ / ] | Switch to the previous or next project. |
| G, then W, N, R or I | Go to the first chat that is working, needs you, is ready for review or is idle. |
| N | The next chat that needs you: questions first, then unread replies. |
| / or ⌘F | Filter the chats as you type. Return keeps the filter; Esc clears it. |
| X | Select or unselect the card in focus. ⇧↑ / ⇧↓ select as you move, and ⌘A selects every chat in the current view. ⌘-click and ⇧-click work too. Changing projects clears the selection. |
| Return or O | Open the chat in its app. The board stays open. |
| E or Delete, L, F, U | Archive, move to Later, favorite, mark read or unread: the selected chats, or the one in focus. Z or ⌘Z undoes. |
| R | Have Codex brief the chats again now. |
| ⌘⇧C | Copy the chats' briefs, to paste into a message or a standup. |
| Esc | One step back: the filter, then the selection, then chats you opened in the list, then the focus. |

To give a chat Side Eye does not find a row of its own, choose **Add chat link…** from the menu bar icon and paste the chat’s share or deep link.

## Usage

**Usage**, the last tab in the sidebar, shows how much of its quota each agent app you use has spent. Press Tab to reach it, or choose **Show Usage** in the menu bar icon’s menu. Each app has a band with its name and plan, then a bar for each window with the share used and when it resets; a bar turns amber from 80%. Shares are always what is used: Antigravity’s own panel shows what is left, so its 2% is Side Eye’s 98% used. Hover a share to see what is left. It reads the numbers each app already keeps on your Mac when you open the tab, and again when you press R. For Claude Code, Cursor and Antigravity, which keep none, it can ask instead: press **Show usage** beside the app, or switch it on under **Settings → Apps**; [Privacy](#privacy) says exactly what each sends where. An app you switched off in **Settings → Apps** is left out.

| App | What Usage shows | Where it comes from |
| --- | --- | --- |
| Codex | The 5-hour and weekly windows, each with how much is used and when it resets; a limit of its own for one model, by that model’s name; the credits balance; the plan. | The rate-limit reading Codex writes into its session log after each turn, in `~/.codex/sessions`. |
| Grok Bot | The weekly allowance, how much is used and when it resets; a prepaid balance if there is one; the plan. | The weekly reading Grok Bot keeps among its saved data, in `~/Library/Application Support/Grok Bot`. |
| Cursor | The plan. With **Show usage** on: the share of included usage spent this billing period and when it ends; the Auto and other-model pools; credits you were given, how much is left and when they expire; spending, split into what the plan includes and any free bonus Cursor adds; Cursor’s own note, such as a limit you hit; an on-demand limit if you have one. | Cursor’s settings database for the plan. Usage comes from Cursor’s server. |
| Claude Code | With **Show usage** on: the 5-hour and weekly windows, the Opus and Sonnet weekly limits and any other model’s own limit, each with how much is used and when it resets; extra usage if it is on; the plan. | Anthropic’s usage address, the same one Claude Code’s `/usage` reads. Claude Code keeps no current usage on disk. When the Claude app starts Claude Code, it may hand Claude Code a sign-in that is never saved to the Keychain; Usage then says Claude Code keeps no sign-in of its own to ask with. |
| Antigravity | With **Show usage** on: the 5-hour and weekly windows of each model group, such as Gemini models and other models, each with how much is used and when it resets; Google AI credits; the plan. | Antigravity’s own server on your Mac, from the quota panel it shows in its window. |

- **How fresh it is.** Each app’s band says how old its reading is, such as 5m. Codex writes a reading only when it answers, so its numbers are as of your last Codex turn. Grok Bot refreshes its own reading while it is open.
- **A window that has reset since.** If a window’s reset time has passed since the reading, the line says it reset and that there is no reading since, rather than showing the old share.
- **Apps without numbers** say **Usage not stored on this Mac**, and the three that can fetch it offer **Show usage**, with what it would ask and where. Side Eye does not estimate.
- **While a fetch runs** the app’s band shows a spinner, and an app with no numbers yet says, for example, **Asking Anthropic**. **If it fails**, the reason replaces it in plain words, such as no internet connection, Antigravity not running, or a sign-in the server refused, and the last numbers stay with their time.

## Summaries

With summaries on, Side Eye writes one sentence per chat about the latest request, the result and any next action. It shows in previews, on hover and in nudges. Summaries are optional and off until you ask for them.

- **Getting them.** Press **Install** under **Settings → General**, or in the welcome window. Side Eye fetches Qwen3.5-2B, a 1.1 GB model, from Hugging Face, checks it against a published SHA-256 and keeps it in `~/Library/Application Support/Side Eye/Models`. A file that fails the check is deleted. Settings can remove the model again.
- **Without the model.** Settings marks it **Not installed**. With previews on, the sidebar says so too, by the model’s name, in a note at the top with an **Install…** button that opens Settings. Close the note and it stays away.
- **Where they run.** On your Mac, on [llama.cpp](https://github.com/ggml-org/llama.cpp), which the release download carries inside the app. Side Eye starts it only when needed, talks to it over a private Unix socket and shuts it down when idle.
- **What they read.** Bounded excerpts from the apps’ local caches. Summaries are kept in memory only. Sorting chats into projects reads only what the cockpit shows: app, folder, repository, title and summary, plus the remote in a Claude Code chat's folder's git settings. Where a recent transcript is absent, a row relies on what its app reports.
- **The first one is slow.** The very first summary on a Mac takes about 15 seconds longer on Apple silicon, while macOS prepares the model’s GPU code. After that it is cached.

A nudge shows the same sentence. If the sentence is ready only after the nudge appears, Side Eye adds it to the visible card.

The exact model and its license are in [the model notes](ModelLicenses/SideEyeSummary.md).

## Apps

These limits apply to the regular scan. [Search](#search-all-chats) can also find older chats.

| App | Discovery and signals | Switching |
| --- | --- | --- |
| Codex | Up to 32 non-archived chats active in the last 24 hours. Completion and read state come from local history. Input requests use the installed app’s live status when available. | Exact thread link |
| Claude Code | Live Desktop and terminal sessions, plus available CLI background jobs. Subchats stay out by default. Working, waiting, and completion come from the session registry and CLI. | Exact Desktop link or terminal TTY. Terminal switching can require macOS Automation access. Ghostty needs 1.4 or later for TTY lookup. |
| Cursor | Local agent chats and cloud agents active in the last 48 hours, from the agents window’s saved roster and the editor’s chat list. Status comes from the running, waiting, approval, and unread fields they hold; a chat whose subagents or project workers still run counts as working, and one with a subagent or worker waiting for you needs you, as in Cursor’s own list. | Exact local or cloud agent link |
| Grok Bot | Agent chats active in the last 48 hours. The local roster supplies unread replies and requests for input. | Exact agent link. The roster identifies the agent even when an unread reply is in one of its subthreads. |
| Antigravity | Chats active in the last 48 hours, from the list Antigravity keeps on disk. The list says which agents are running, which wait for your approval or answer, and which replies you have read. Archived chats, subagents’ chats and side questions stay out, as they do in Antigravity’s own list. | The exact chat once you allow Accessibility; otherwise Antigravity comes to the front. |

Side Eye scans local metadata about every four seconds and keeps archived chats and app settings in local preferences. Changes to apps’ local formats can affect discovery or state reporting.

**Settings → Apps** lists the five apps. Each says how many chats the last scan found, or why it found none.

- **Codex.** Scheduled automation runs are hidden by default. Turn on **Include scheduled automation runs** to include them in the sidebar, the pill’s count and nudges.
- **Claude Code, subchats.** Side chats, forks and sessions another chat started are hidden by default: from the lists, the pill’s count, nudges and search. Turn on **Include subchats** to show them. One you detach from its parent in Claude Desktop counts as a chat of its own.
- **Grok Bot, main agents.** To show only your main agents, choose **Main only** next to **Agents shown** and check as many agents as you like. The choices hold every agent in Grok Bot, including archived ones and ones with no recent chat. An agent you create later is shown by itself unless you turn off **Show new agents automatically**. The sidebar shows a **Main** badge on your marked agents.
- **Grok Bot, Working.** Grok Bot keeps no running flag on disk, so Side Eye reads the end of each transcript. A chat counts as working while a request waits for its first answer (up to 10 minutes for yours, 15 for one from another agent), for 5 minutes after a short first reply or a progress note such as “The search is running”, and for 20 seconds after any other message, because agents usually send several in a row.
- **Cursor, agents window.** Cursor 3 keeps the chats of its agents window in a roster, and its cloud agents in a list beside it that says which are running. It saves both only while it is open, and to disk about once a minute at most. Side Eye reads both, so a cloud agent can show as working, or as finished, up to a minute after it is, and a run shorter than that can go by unseen. Cursor 3 writes a cloud agent’s turn to disk when the turn ends, so its summary tells what you asked and what the agent answered once the run is over, and names only the chat while it runs. While Cursor is closed, an agent that was running when it quit shows **Status unavailable**. Chats from other apps that Cursor lists, such as Claude Code, come from those apps.
- **Antigravity, opening a chat.** Antigravity has no links to its chats, so Side Eye opens one by pressing its row in Antigravity’s sidebar, which takes the macOS Accessibility permission. Settings → Apps and the welcome window offer **Allow…** under Antigravity, and only when Antigravity is on this Mac and switched on. Without the permission, or for a chat Antigravity does not list in its sidebar, Return brings Antigravity to the front and you pick the chat there; without the permission Side Eye also says so. The permission stays after an update, because every release is signed with the same certificate. A permission given to a build signed another way, such as one from before releases were signed, still shows as switched on in Privacy settings while macOS refuses it: press **Allow…** again, and Side Eye clears that entry and macOS asks afresh.
- **Antigravity, Working.** A chat counts as working while its agent runs or waits on subagents it started. Once Antigravity has quit nothing runs, so a chat it left marked as running shows as finished.
- **Read replies.** Grok Bot, Cursor and Antigravity report a reply you have read as read rather than idle, so it stays under Review until you archive it.

## Build and check

`Scripts/package.sh` builds Side Eye.app for this Mac. `Scripts/release.sh` builds the download: a universal app with llama.cpp’s server inside, zipped, with its checksum in `dist/`. It needs cmake (`brew install cmake`). Pushing a tag such as `v0.18.0` that matches the `VERSION` file runs the release workflow, which publishes the zip as a GitHub release. The install command finds the newest release by itself.

To check a build, run:

```sh
./Scripts/package.sh "/path/to/Side Eye.app"
"/path/to/Side Eye.app/Contents/MacOS/SideEye" --self-test
"/path/to/Side Eye.app/Contents/MacOS/SideEye" --ui-check
"/path/to/Side Eye.app/Contents/MacOS/SideEye" --diagnostics
```

- `--self-test` runs the logic checks on sample chats and prints what passed.
- `--cockpit-check` opens the cockpit on sample chats from several repos, with a stand-in for the model that sorts them into projects, checks its grouping and keys, and prints how long it took to open. With `SIDE_EYE_PREVIEW_DIRECTORY` set, it saves pictures of it there.
- `--ui-check` opens the sidebar with sample chats and checks its layout and keys. Run it with the main app closed so it can register the same shortcuts. Add `--pointer-check` to test the real global shortcut and pointer hover, which briefly moves the pointer. `--settings-check` and `--welcome-check` open those two windows without touching your settings.
- `--board-check` opens the board on the same sample chats, checks the list and the columns, their keys, palette, filter and selection, that the selected row stays in place while the list changes depth, and its Dock icon, and with `SIDE_EYE_PREVIEW_DIRECTORY` set saves pictures of it there. It does not take the keyboard, so typing elsewhere while it runs cannot reach it.
- `SIDE_EYE_COCKPIT_SNAPSHOT=/path/to/file.png` set when starting the app itself (`Side Eye.app/Contents/MacOS/SideEye`), with the installed copy quit, opens the cockpit on your real chats after 12 seconds, draws it into that file and quits. `SIDE_EYE_COCKPIT_SNAPSHOT_WAIT` sets how many seconds it stays open first, 4 by default; with briefs on, give Codex about 60.
- `--brief-check` has your real Codex CLI brief the newest chat from each app (three, or `SIDE_EYE_BRIEF_COUNT`, which goes on to the next newest) and prints the briefs, their notes and how long they took. With `SIDE_EYE_PREVIEW_DIRECTORY` set, it saves pictures of those chats in the Board’s list there. It sends those chats to OpenAI as briefs do, and saves nothing. With a count of 0 it asks Codex nothing and draws your current chats from the briefs you already have.
- `--diagnostics` first prints the Usage tab in words as it would open now: percentages, reset times and plans, no chat text. It fetches only for apps whose **Show usage** is on, and never prints a token. Then it scans your real chats and, after about 15 seconds, prints counts only: chats per app, how many can be opened, and how many summaries were generated locally. A newly built copy can report none generated on its first one or two runs: its server is still compiling GPU code when the report prints. Run it again.

A copy you build yourself has no llama.cpp server inside and uses Homebrew’s (`brew install llama.cpp`). To put one in, install cmake, run `./Scripts/llama-server.sh /tmp/llama-server` and set `SIDE_EYE_LLAMA_SERVER=/tmp/llama-server` when running the packaging script. That script fetches llama.cpp at a pinned commit and builds its server with nothing left to load from Homebrew. `./Scripts/release.sh` does both steps. To build a copy with the model inside as well, set `SIDE_EYE_SUMMARY_MODEL` to the verified GGUF file.

## Acknowledgements

[Linear’s design refresh](https://linear.app/now/behind-the-latest-design-refresh), [Mobbin’s navigation references](https://mobbin.com/blog/how-to-use-mobbin-mcp), and the [Wispr Flow edge bar](https://docs.wisprflow.ai/articles/1790396454-move-and-dock-the-flow-bar-on-desktop) informed the overlay. [Codex deep links](https://learn.chatgpt.com/docs/reference/commands#deep-links) and the [Claude Code agent view](https://code.claude.com/docs/en/agent-view#read-session-state-from-a-script) document the underlying entry points. Summaries run on [llama.cpp](https://github.com/ggml-org/llama.cpp) and Qwen3.5-2B; their licenses are in [ModelLicenses](ModelLicenses).

## License

[MIT](LICENSE).
