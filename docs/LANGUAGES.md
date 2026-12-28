# Languages

Mouthtype supports 38 languages: the 25 Parakeet v3 languages, plus 13 through Whisper Turbo. 18 are in Beta: those 13, and Greek, Latvian, Lithuanian, Maltese and Slovenian. English gets every cleanup rule; other languages get the smaller set below.

> [!NOTE]
> Japanese, Hindi and Tamil were introduced as Beta in 0.7.0 and remain in Beta. Arabic, Catalan, Chinese, Hebrew, Indonesian, Korean, Malay, Norwegian, Turkish and Vietnamese are new in 0.14.0. All 13 use the multilingual Whisper Turbo model (a separate 1.6 GB download, no live words). Nobody fluent has checked them in the app.

> [!NOTE]
> Dictation language is separate from the language of the app. Mouthtype's menus and settings are English only.

## Choosing a language

**Settings → General → Language** has three kinds of choice.

| Choice | What happens |
| --- | --- |
| Auto-detect (the default) | Each take picks its language from what you said, among the languages in your Auto-detect list. |
| English | Every take is English. Nothing is detected. |
| Any other listed language | Every take is that language. Nothing is detected. |

- The info button beside the Language row shows the same English-only breakdown as the support matrix below.
- When Auto-detect is chosen, **Auto-detect languages** beside it picks the list. The list starts as the languages in your Mac's preferred language list that Mouthtype supports, with English added if missing, copied once on upgrade so nothing changes. Your Mac's list isn't read after that. The menu shows the language, or a count when there are several, and at least one language stays selected.
- With only English in the list, Auto-detect skips detection and behaves exactly as 0.5.0 did on an English-only Mac.
- With two or more candidates, Mouthtype reads each finished take's language from its text, using Apple's language recognizer on your Mac. Whisper also says which language it heard, and only ever one on your list. Parakeet doesn't say.
- Letters outside Latin come first: Japanese kana, Chinese characters, Korean, Arabic, Hebrew, Devanagari, Tamil, Cyrillic and Greek. If Whisper's answer is a listed language that uses the script, that's the take's language. If not, and more than one word in three is in that script, it's a listed language that uses it, and kana means Japanese. Numbers don't count, and a single Greek letter such as μ is read as a symbol. When two listed languages could have written it, a telling letter such as і, є or ы picks one, or else the recognizer if it's confident and there are 3 words or more. Otherwise it's the first of them.
- A name split in two counts once, so "Ask 佐藤さん about it" stays English. A sentence with only one word in another script, among English ones, can be read as English when Whisper didn't name the other language.
- Other Latin text under 8 words uses Whisper's answer. From 8 words the text comes first: the one listed Latin-script language if there's only one, otherwise the recognizer's answer when it's confident, then Whisper's.
- Apple's recognizer can't name Estonian, Latvian, Lithuanian, Slovenian, Maltese or Malay. When Whisper says one of those and it's on your list, Mouthtype keeps it unless a take of 8 words or more is plainly English.
- With no Whisper answer, a take with fewer than 3 words uses the first language on your list, normally English.
- If the recognizer can't tell and one of those six is listed, a take with 8 or more words, more than half of them in lower case, is read as one of them. A letter from its own alphabet picks which, and without one it's the first of the six on your list. A shorter Parakeet take needs one of those letters, such as ą, ē, õ, č or ħ, outside names. So a short Lithuanian or Slovenian take with no such letter is read as English when English is first. They all get Basic cleanup.
- Some close pairs can't be told apart from text. A right Whisper answer settles a short take, and any take in Slovenian or Malay. A longer Danish take can still read as Norwegian. Without a Whisper answer, most Slovenian reads as Croatian and Malay as Indonesian. Pick the language yourself if that matters.
- Whisper takes with two or more candidates only let Whisper detect one of them, for each 30-second stretch of audio. The take's language is then settled as above. When nothing in the text decides it, Whisper's answer is used, and after that the first language on your list.
- A setting that includes one of the 13 Whisper languages uses Whisper Turbo for every take, including English in that Auto-detect set. The first use downloads a separate model of about 1.6 GB. Settings and Setup show its preparation state. Settings changes prepare the new model before another recording can start; a take already recording keeps its original language.
- Live words aren't available while using Whisper Turbo. The saved Live words preference applies again when you return to a Parakeet language setting.
- Each take has one language. Switching language in the middle of a sentence isn't supported. The speech model usually keeps both languages in the text, but cleanup treats the take as one language.
- Pick the language yourself if Auto-detect keeps guessing wrong for you.

## Support matrix

Word error rates are from FluidAudio's published FLEURS results for Parakeet v3. Lower is better. Languages marked Beta are the ones at 25 percent or worse, where expect more corrections. Portuguese isn't in the published table.

| Language | Recognition (FLEURS word error) | Thorough cleanup |
| --- | --- | --- |
| English | 5.4 percent | Yes |
| Italian | 4.0 percent | Yes |
| Spanish | 4.5 percent | Yes |
| French | 5.9 percent | Yes |
| German | 5.9 percent | Yes |
| Russian | 7.2 percent | Yes |
| Ukrainian | 7.2 percent | Basic only |
| Dutch | 7.8 percent | Yes |
| Polish | 8.6 percent | Yes |
| Portuguese | Not published | Yes |
| Czech, Slovak, Bulgarian, Croatian, Romanian, Finnish | 12 to 15 percent | Basic only |
| Swedish, Hungarian, Estonian, Danish | 16 to 20 percent | Basic only |
| Lithuanian (Beta) | 25.0 percent | Basic only |
| Maltese (Beta) | 25.2 percent | Basic only |
| Latvian (Beta) | 27.1 percent | Basic only |
| Slovenian (Beta) | 27.4 percent | Basic only |
| Greek (Beta) | 36.9 percent | Basic only |

These Whisper languages are all in Beta. The scores are from FLEURS test recordings, 100 clips each, with the language picked. FLEURS is people reading sentences aloud, so everyday dictation will likely do worse. Chinese, Japanese, Korean and Thai are scored by character, the rest by word. Don't compare these with the table above.

| Language | Speech model | Error on read speech | Thorough cleanup |
| --- | --- | --- | --- |
| Catalan (Beta) | Whisper Turbo | 5.3 percent of words | Basic only |
| Korean (Beta) | Whisper Turbo | 5.0 percent of characters | Basic only |
| Japanese (Beta) | Whisper Turbo | 5.8 percent of characters | Basic only |
| Turkish (Beta) | Whisper Turbo | 7.4 percent of words | Basic only |
| Indonesian (Beta) | Whisper Turbo | 8.0 percent of words | Basic only |
| Vietnamese (Beta) | Whisper Turbo | 9.6 percent of words | Basic only |
| Malay (Beta) | Whisper Turbo | 9.6 percent of words | Basic only |
| Chinese, Mandarin (Beta) | Whisper Turbo | 10.4 percent of characters | Basic only |
| Norwegian, Bokmål (Beta) | Whisper Turbo | 11.4 percent of words | Basic only |
| Arabic (Beta) | Whisper Turbo | 15.6 percent of words (5.0 of characters) | Basic only |
| Hebrew (Beta) | Whisper Turbo | 27.8 percent of words (11.6 of characters) | Basic only |
| Hindi (Beta) | Whisper Turbo | 35.3 percent of words (15.7 of characters) | Basic only |
| Tamil (Beta) | Whisper Turbo | 72.6 percent of words (22.2 of characters) | Basic only |

Expect a lot of corrections in Hindi and Tamil. Earlier versions of this page said 18 and 27 percent, which came from five clips of computer voices each. About one clip in ten in these two also took around 10 seconds to transcribe.

- Chinese comes back in Simplified characters.
- Chinese and Arabic often come back without punctuation. Only 15 Chinese clips and 3 Arabic clips in 100 had any.
- Nobody fluent has checked any of these.

Basic only means the take gets the Basic rules and the Thorough model doesn't run for that language yet. Synthetic clips verify routing and script output; a fluent tester still needs to check real dictation.

## What runs outside English

| Stage | Outside English |
| --- | --- |
| Punctuation and capitalization from the speech model | Runs |
| Your dictionary and snippets | Run. One dictionary covers every language, so a heard form you saved applies in all of them. |
| Spoken technical notation ("U S B" to USB) | Runs |
| Whitespace tidy, insertion spacing, tone's drop-final-stop | Run |
| Fillers and stutter collapse | English only |
| Spoken commands and slash commands | English only |
| Counted lists | English only |
| Self-correction ("no, I mean") | English only |
| Number formatting | English only |
| Swearing removal and the Formal tone's promise | English only |
| Boost saved words | English only. It runs when English is a candidate. |
| Dictionary suggestions | Only from English takes that weren't translated |

These rules are off because they match English words. "Ten" is a number in English and a different word in Polish, Czech, Slovak and Dutch, and "no" is a negation in Spanish, Italian and Portuguese. Running them on those languages would change text that was right.

### Cleanup levels

| Level | Outside English |
| --- | --- |
| Off | The speech model's text as it is. |
| Basic | The rows above. |
| Fast | English only. In another language Mouthtype uses Basic and says so under the level choice. |
| Thorough | German, Spanish, French, Italian, Portuguese, Dutch, Polish and Russian. Other languages get Basic. |

Thorough's language support comes from a measured run (see the [Thorough cleanup by language evaluation](evals/language-cleanup-2026-10.md)). On its fixture set the model's output passed the safety guard and stayed in the spoken language for all eight, with no translation. The fixtures are small, 9 to 12 takes per language, and mostly already-clean text, so treat it as a first pass and not a guarantee. Thorough is given more time per word for Polish, Russian and Greek, because their words take the model more work than English ones.

### Translation

- The [translate shortcut](SETTINGS.md#style) translates one take from the language you dictated in into the one you chose, using Apple's translation on your Mac. It needs a language download from Apple, and the pairs on offer are Apple's. Translation quality wasn't measured.

## What the measurements say

These are Mouthtype's own engine measurements from 22 October 2026, using synthetic speech from macOS voices, 5 sentences per language, so real speech will be worse. They explain the choices above.

- Parakeet's language setting is a script filter, not language conditioning. It only blocks tokens in the wrong script. For Latin-script languages (German, French, Spanish, Italian, Portuguese, Dutch, Polish) the English setting, no setting and the language's own setting produced identical text on all 35 clips.
- Russian, Ukrainian, Bulgarian and Greek need no English hint (Russian and Greek were measured). With the English hint, Russian had 86.8 percent word error and Greek 90.4 percent, all of it Latin transliteration. With no hint, Russian had 1.5 percent and Greek 34.2 percent. Mouthtype sends no English hint whenever one of those languages is a possibility.
- Parakeet is fast, about 53 ms for a typical clip. Whisper large-v3 turbo is about 690 ms, and about 940 ms for Greek.
- Parakeet doesn't detect language. Mouthtype detects from the transcript, which got 50 of 50 right on the languages Parakeet supports when limited to the candidate languages.
- Spoken language switching inside a take: Parakeet kept both languages in all 5 test clips. This is a test result, not a supported feature.
- Whisper engines now decode in the resolved language, or detect it, instead of forcing English. Forced English made Whisper translate or return nothing for non-English speech (47.9 percent word error on the Latin set).

## Not supported yet

| Language | Status |
| --- | --- |
| Telugu, Bengali, Kannada and other Indian languages | Not supported. Parakeet v3 has no Indian-language support and returns romanized gibberish that looks like text. Whisper measured 41 to 74 percent word error for Telugu, Bengali and Kannada on synthetic speech. A dedicated model (AI4Bharat IndicConformer) is the planned route for real quality. |
| Thai | Not offered. It measured 15.4 percent character error on FLEURS test (100 clips), over the 12 percent limit for languages without spaces. |
| Cantonese, Norwegian Nynorsk and others | Not supported. |
| Indian English | Works on the default path (6 percent word error on synthetic speech). |

Hindi and Tamil run through Whisper Turbo, not IndicConformer. IndicConformer isn't integrated.

## Other limits

- A language other than English is only as good as the speech model. Parakeet decodes in the language it hears, and the language setting can't force it. A hesitant take in German can still come back in English.
- Number formatting, spoken commands, fillers and self-correction in other languages are future work. Per-language versions are not implemented.
- French punctuation spacing before `?`, `!`, `:` and `;` is kept as the speech model writes it.
- See [known limits](KNOWN-LIMITS.md) for the rest.
