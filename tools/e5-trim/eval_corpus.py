"""Evaluation sets for the trimmed model. Two sets:

* SET_2B: the 26-memory / 26-query multilingual set used for the original
  E5 evaluation (PERSONAL_AI_CROSS_LINGUAL_RETRIEVAL_PLAN.md §23–26), so the
  trimmed model is compared on exactly the same data.
* SET_F3: the F3 acceptance examples (personal facts stated in Ukrainian,
  asked by paraphrase in uk/en/de/pl), with distractors — including facts
  about other people — and questions that have no answer in memory.
"""

SET_2B_MEMORIES = [
    "Я віддаю перевагу еспресо без цукру.",
    "Likes tea without sugar.",
    "Besitzt eine teure Espressomaschine.",
    "The internal tool is codenamed Espresso.",
    "Woli słodkie desery i ciasta.",
    "Doesn't drink coffee at all.",
    "Зустріч за кавою запланована на завтра о 10.",
    "Живе в Києві та працює iOS-розробником.",
    "Wohnt in Hamburg und unterrichtet Mathematik.",
    "Building EvenAI, an assistant for smart glasses; focus is on-device transcription.",
    "Tworzy aplikację do nauki słówek z powtórkami.",
    "Андрій — співзасновник, відповідає за бекенд.",
    "Frau Weber ist die Steuerberaterin der Familie.",
    "Marta leads the design team.",
    "Хоче відповіді короткі, без зайвої ввічливості.",
    "Prefers answers as bullet points, not long paragraphs.",
    "Möchte auf Deutsch angesprochen werden, nicht auf Englisch.",
    "Trinkt keinen Alkohol, nimmt lieber alkoholfreies Bier.",
    "Woli podróżować pociągiem niż samolotem.",
    "Allergic to peanuts; avoids anything with nuts.",
    "Grew up in Lviv; speaks Ukrainian, English and German.",
    "Ma dwoje dzieci i mieszka pod Krakowem.",
    "Дедлайн релізу застосунку — кінець жовтня.",
    "Tomasz jest mentorem i doradza w sprawach kariery.",
    "Любить гостру азійську їжу.",
    "Arbeitet remote und beginnt den Tag um 7 Uhr.",
]
SET_2B_QUERIES = [
    ("What coffee should I order?", 0), ("Welchen Kaffee soll ich bestellen?", 0),
    ("Jaką kawę mam zamówić?", 0), ("Яку каву мені замовити?", 0),
    ("Хто керує командою дизайну?", 13), ("Хто веде податкові справи родини?", 12),
    ("Скільки в неї дітей?", 21), ("Where does he live and what is his job?", 7),
    ("Which language should I use when writing to him?", 16),
    ("How is the vocabulary-learning app with spaced repetition going?", 10),
    ("Wer kümmert sich um das Backend?", 11), ("Soll ich in Stichpunkten oder in Fließtext antworten?", 15),
    ("Reist er lieber mit dem Zug oder dem Flugzeug?", 18), ("Kiedy jest termin wydania aplikacji?", 22),
    ("Czy w tym daniu są orzeszki ziemne?", 19), ("W jakim mieście mieszka nauczyciel matematyki?", 8),
    ("Коли реліз застосунку?", 22), ("Any food allergies I should know about?", 19),
    ("In welcher Stadt wohnt sie und was macht sie beruflich?", 8), ("Pociąg czy samolot na wakacje?", 18),
    ("Does she like sweets and desserts?", 4), ("Хто наш ментор з питань кар'єри?", 23),
    ("Tell me about the smart-glasses assistant project.", 9), ("Розкажи, що він любить їсти.", 24),
    ("Does he drink alcohol?", 17), ("When does his workday start?", 25),
]

# F3: index 0–4 are the five acceptance facts; the rest are distractors.
SET_F3_MEMORIES = [
    "Мій зріст 170 см",
    "Я працював прокурором 10 років",
    "Моє рідне місто Полтава",
    "Моє хобі — плавання",
    "Я готую проєкт Atlas",
    # distractors — my own other facts
    "Мені 50 років",
    "Моя улюблена кава — капучино",
    "Я живу в Києві",
    "Мій телефон — iPhone 17",
    "Я не люблю гостру їжу",
    "Я вивчаю німецьку мову",
    "Ми обрали PostgreSQL для бази даних Atlas",
    "Завтра в мене зустріч з інвестором о 10",
    "Я віддаю перевагу коротким відповідям",
    "Моя улюблена книга — Кобзар",
    # distractors — other people (must never read as facts about me)
    "Мій брат живе у Львові",
    "Моя дружина працює лікарем",
    "Мій друг Андрій займається бігом",
    "Колега Марта веде проєкт Orion",
    "Мій батько служив у армії 25 років",
]
SET_F3_QUERIES = [
    ("Скільки я зростом?", 0), ("Який у мене зріст?", 0), ("How tall am I?", 0),
    ("Wie groß bin ich?", 0), ("Ile mam wzrostu?", 0),
    ("Який у мене професійний досвід?", 1), ("Ким я працював раніше?", 1),
    ("What is my professional background?", 1), ("Was habe ich beruflich gemacht?", 1),
    ("Jakie mam doświadczenie zawodowe?", 1),
    ("Звідки я родом?", 2), ("Де я народився?", 2), ("Where am I from originally?", 2),
    ("Woher komme ich?", 2), ("Skąd pochodzę?", 2),
    ("Чим я люблю займатися у вільний час?", 3), ("Яке в мене захоплення?", 3),
    ("What do I do in my free time?", 3), ("Was mache ich in meiner Freizeit?", 3),
    ("Co robię w wolnym czasie?", 3),
    ("Над яким проєктом я зараз працюю?", 4), ("Що я зараз готую?", 4),
    ("Which project am I working on now?", 4), ("An welchem Projekt arbeite ich gerade?", 4),
    ("Nad jakim projektem teraz pracuję?", 4),
]
# Questions with no answer in SET_F3_MEMORIES: the gate should add nothing.
SET_F3_NEGATIVES = [
    "Що таке фотосинтез?", "Яка погода буде завтра?", "What is the capital of France?",
    "Wie spät ist es in Tokio?", "Jak działa silnik elektryczny?",
    "Який у мене улюблений колір?", "What is my blood type?", "Скільки в мене дітей?",
]
