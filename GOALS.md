# Goals

Claret should be the quickest way to find a file or switch apps, for a first-time user and a power user alike, while staying small and minimal.

Three goals are climbed. The limits must hold in every round.

| Goal | How it is scored | v0.8.2 | Target |
|---|---|---:|---:|
| 1. Everyday tasks just work | 16 tasks, driven through a hidden copy of the real app | 6 of 16 | 16 of 16 |
| 2. The right file comes first | 45 hidden searches, written by Astra, typed with no special symbols | 34 of 45 | 42 of 45 |
| 3. It makes sense and looks good | Lowest overall score from fresh, blind Astra and Opus reviews of 9 screens | 5.5 of 10 | 9 of 10 |

| Limit | v0.8.2 | Must stay at or under |
|---|---:|---:|
| Opening the window, slowest 5% | 2.2 ms | 16 ms |
| Showing results after typing, slowest 5% | 14.2 ms | 25 ms |
| Program files | 0.73 MB | 1.0 MB |
| Memory, with a small test home folder | 18.3 MB | 25 MB |
| Processor use when idle | 0.0% | 0.5% |

`build.sh`, the 60-case search suite and the rest of CI must also stay green. The five `nothing_there` searches must stay at 5 of 5, so that Claret never pads results to score better.

The times start when the request reaches Claret, so they leave out the key press itself. Unchanged builds gave 11 to 17 ms for showing results, so small moves there mean nothing. They are one Mac's numbers, not a comparison with other launchers.

## One round

1. Pick one change from the failed tasks, the missed searches in `find_dev.json`, or the reviewers' problems. Goal 1 comes first, then 2, then 3.
2. Build it and run `score.py`. Undo the change if its goal does not improve or a limit breaks.
3. If it improved, run `score.py --holdout --shots DIR`. Goals 1 and 2 may not fall. For goal 2, the hidden searches must improve by at least 2. Repeated runs give the same score, but one search is too small a gain to trust.
4. After a batch of kept changes that people can see, get new reviews: two from Astra and two from Opus, each in a new session that has seen no earlier score, target or change list. Whoever built the change never reviews it. The lowest score counts.
5. Turn the problems both reviewers name into the next round's changes.

Stop when all three targets are met on the same commit, or after two rounds in a row with no kept gain. Do not change a task, search, prompt or limit in the same round as the app. If a check is wrong, fix it alone and score the old build again.

## Keep the test honest

- Do not open `~/.local/share/claret-evals/holdout.json` or its log. Astra wrote it from `eval/goals/holdout_prompt.md`, and the scorer prints only totals for it.
- If someone reads it, move it into the practice set and ask Astra for a new one.

## Run it

```bash
./build.sh
cd eval/goals
python3 score.py --holdout --shots /tmp/claret-shots --out /tmp/claret-score.json
python3 review.py /tmp/claret-shots --opus opus1.json opus2.json --out /tmp/claret-reviews.json
```

The scorer opens a transparent copy of Claret with invented files in a temporary home folder. It takes no shortcut or keyboard focus, and it records actions such as opening an app instead of doing them. It takes about 90 seconds.

For the Opus reviews, start two fresh Opus sessions that see only `review_prompt.md` and the images, and save each JSON reply.

## v0.8.2, by part

Hidden searches: any order 5/5, joined names 5/5, accents 5/5, nothing there 5/5, partial words 4/5, typos 3/5, folder and name 3/5, newest version 3/5, kind of file 1/5.

Reviews: Astra 6, 6.5, 5.5 and 6, Opus 5.5 and 5.5. The first four read in full named the same top gaps: "help" finds nothing, "shortcut" leads to Apple's Shortcuts app, Cmd+K does nothing, and the search box does not say what to type.

## Rounds

| | Everyday tasks | Right file first, hidden | Reviews, lowest | Opens | Shows results | Program | Memory |
|---|---:|---:|---:|---:|---:|---:|---:|
| v0.8.2 | 6 of 16 | 34 of 45 | 5.5 | 2.2 ms | 14.2 ms | 0.73 MB | 18.3 MB |
| Round 1 | 16 of 16 | 34 of 45 | 7 | 1.8 ms | 11.1 ms | 0.75 MB | 18.3 MB |
| Round 2 | 16 of 16 | 45 of 45 | 7.5 | 2.0 ms | 10.8 ms | 0.76 MB | 18.4 MB |
| Round 3, not kept | 16 of 16 | 45 of 45 | 7.5 | 2.2 ms | 8.9 ms | 0.76 MB | 17.9 MB |
| Round 4 | 16 of 16 | 45 of 45 | 8 | 1.7 ms | 13.9 ms | 0.76 MB | 17.9 MB |
| Round 5, no gain | 16 of 16 | 45 of 45 | 8 | 1.6 ms | 8.2 ms | 0.76 MB | 17.7 MB |
| Round 6, no gain | 16 of 16 | 45 of 45 | 8 | 2.7 ms | 12.5 ms | 0.80 MB | 17.5 MB |

Round 1 added help, picking a new shortcut in the window, actions on Cmd+K, a search box that says what to type, spoken rows for VoiceOver, and file search up to 200,000 files. Reviews: Astra 7.5 and 7.5, Opus 7 and 7. All four said that the opening list looks alphabetical instead of showing recent apps first, and that a file row does not hint at Cmd+K. Three named the weak scattered matches for "cal", and three the folder path repeated on every row while browsing.

Round 2 taught file search to match whole words, short forms, joined names, typos, month names, kinds of file such as "photo", and folder names together, and to put the newest version first. The scan now records when every file last changed. The opening list starts with the apps used most recently, a selected file mentions Cmd+K, weak app matches are dropped, and folders list in name order. With 198,000 files on a busy Mac, eight searches took 5 to 37 ms. Reviews: Astra 7.5 and 7.5, Opus 7.5 and 7.5. All four said that help tips look like commands, and that a selected folder does not say what Return does. All four also asked for a clearer hint on the opening screen, and two called the red running dots unclear.

Round 3 added a line at the bottom that says in words what each key does, Copy File, a Finder search when nothing matches, and folder locations written as "Documents › Clients". Return now goes into a folder while browsing. It took four sets of reviews, with fixes between them. Opus went from 7.5 to 8, but Astra ended at 7.5 and 7.5, so the lowest score did not move and the round was not merged by itself. One bug fix from it was: right after launch, the opening list could be alphabetical instead of showing running apps first.

Round 4 built on round 3 and added scrolling through long folders, a date on the selected file, calmer colors, and example searches in help. One set of reviews: Astra 8 and 8, Opus 8 and 8. Most said that the opening footer is crowded, that dates should show on every file, and that help rows should say what Return does. The first task needs the opening screen to name the shortcut, so removing that reminder means changing the task first, in a round of its own.

Round 5 put dates on every file, moved the shortcut reminder out of the footer, and reworded help. Reviews: Astra 8 and 8, Opus 8 and 8.

Round 6 added what Tyler asked for: looks, Sleep, Start Screen Saver and Toggle Dark Mode, a check for a shortcut that macOS already uses, a message when an action fails, and the Return hint on the selected row of the opening screen. It also added Open With, Quit, a "Recent apps" heading and a back arrow in folders. Reviews: Astra 8 and 8, Opus 8 and 8. One footer hint for folders changed after the reviews.

Neither round raised the lowest review, so the climb stopped at 8 of 10, one short of its target. The other two targets are met. Both rounds were kept: round 6 holds features that Tyler asked for and builds on round 5, and no limit broke. The reviewers still named the running dots, help rows that mix tips with actions, long footers, and an opening screen that does not mention the arrow keys.
