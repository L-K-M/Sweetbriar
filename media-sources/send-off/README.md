# Send-off sound masters

The four recordings the send-off's sounds are cut from
(docs/design/postmark.md). They come unchanged from Kenney's "RPG
Audio" pack, which its `License.txt` places under Creative Commons Zero
(CC0 1.0):

- Creator: Kenney Vleugels (kenney.nl)
- Source: https://kenney.nl/assets/rpg-audio
- License: https://creativecommons.org/publicdomain/zero/1.0/

| Master           | Sound    | Heard when                          |
| ---------------- | -------- | ----------------------------------- |
| `bookFlip3.ogg`  | `fold`   | the letter folds                    |
| `bookPlace3.ogg` | `strike` | the postmark lands                  |
| `bookFlip2.ogg`  | `unfold` | Undo Send unfolds the letter        |
| `cloth2.ogg`     | `depart` | the envelope leaves the window      |

`scripts/send-off-sounds.sh` trims, filters and quietens them into
`apps/macos/Sweetbriar/Composer/Postmark/send-off-*.caf`. Commit a
changed master and the regenerated files together, and never edit the
derived files by hand.
