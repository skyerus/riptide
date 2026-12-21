# Riptide UI rehearsal

Native SwiftUI visual cues and dual-width simulator checks for Inbox, chat navigation, pairing cards, and streaming replies. The on-demand [Stageshow](../.agents/skills/stageshow/SKILL.md) web-demo skill stays outside the iOS app target; attached simulator frames replace its browser-only film gate.

## Visual rules

- **Surfaces & color:** Use graphite surface steps—not heavy outlines or shadows—to distinguish the active connector, search field, and main chat. Reserve Forged green for selection and activity, and amber for pending requests.
- **Streaming & progress:** Keep replies and formatting stable in place while streaming. Show one progress cue per active action (an approval card or running tool row already communicates state).
- **Navigation & density:** Use real native scrolling, compact rows for scanning, and preserve tab, Inbox search, and transcript scroll state when switching chats.

## Simulator checks

Inspect every user-visible UI change on both **iPhone 18 Pro** and the narrower **iPhone 17e** using fixture data:

- **Side chats drawer:** Run `AgentChatsUITests.testSideChatsDrawerSearchesAndReturnsToTheMainChat` and inspect empty catalog, unmatched search, focused search, and chat creation.
- **Pairing cards:** Run `AgentChatsUITests.testPairingCardsShowProgressRetryAndKeepDecisionsInTheChat` and inspect both tap targets, progress, retry, and recorded decisions at both widths.
- **Workspace & streaming:** Run `WorkspaceUXUITests` and `AgentChatsUITests` (Inbox → approval → Back, reading older transcript content during a live reply, and composer with/without model controls).
