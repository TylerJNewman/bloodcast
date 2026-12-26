Write a set of file-search test cases for a Mac launcher. Do not run commands or read files. Everything must be invented: no real people, companies or private data.

Imagine one ordinary home folder used by a family, a small business owner and a developer. Return JSON only, no prose, in exactly this shape:

{"files": [["Documents/Taxes/2025/Tax Return 2025.pdf", 20]], "cases": [{"id": "h_order_1", "family": "any_order", "query": "2025 tax", "want": ["Documents/Taxes/2025/Tax Return 2025.pdf"]}]}

- `files` is a list of [path relative to home, age in days since last change]. Write 220 to 300 files under Desktop, Documents, Downloads, Pictures, Movies, Music and Projects. Every wanted file must be in the list and must have at least three believable decoys that share words with it.
- `cases` has exactly 5 cases for each of the 9 families below, 45 in total. The query is what a normal person would really type: short, lower case unless there is a reason, no special search symbols.
- `want` lists the file or files that a sensible person would accept as the first result. Usually that is one file. List more only when they are equally right. For `nothing_there` it is an empty list.
- A sensible person looking at only the query and the file list must agree with `want`. Drop any case that is a coin toss.

Families:
1. any_order: words from the name in a different order.
2. partial_words: beginnings of words, or some of the words left out.
3. typo: one realistic slip, such as swapped, doubled, missing or neighbouring letters.
4. joined_names: names written with underscores, dashes, dots, camelCase or dates, searched with plain words.
5. folder_and_name: one word from a parent folder plus one from the file name.
6. kind_word: a word for the kind of file (photo, spreadsheet, pdf, slides, video, song) plus a word from the name, where a same-named file of another kind also exists.
7. newest_version: several versions or yearly copies match equally and the most recently changed one is wanted.
8. accents_and_marks: accents, apostrophes, ampersands or brackets in the name, left out of the query.
9. nothing_there: no file fits, though some share letters. The right answer is no result.
