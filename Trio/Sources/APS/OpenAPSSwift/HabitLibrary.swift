import Foundation

/// The habits the journal can ask about. Nothing here is chosen for anyone: the list starts empty.
enum HabitLibrary {
    static let sleptShort = "auto.sleep"
    static let workedOut = "auto.workout"

    /// Answered from WHOOP, never by hand.
    static let automatic = [
        Habit(
            id: sleptShort,
            name: "Slept under 7 hours",
            question: "Slept under 7 hours?",
            category: "From WHOOP",
            detail: .none
        ),
        Habit(id: workedOut, name: "Worked out", question: "Worked out?", category: "From WHOOP", detail: .none)
    ]

    static let all: [Habit] = entries.map(\.habit)

    /// Matches names, questions, categories and related words, so "coffee" finds Caffeine.
    static func search(_ text: String) -> [Habit] {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return all }
        return entries.filter { entry in
            [entry.habit.name, entry.habit.question, entry.habit.category, entry.related]
                .contains { $0.lowercased().contains(wanted) }
        }.map(\.habit)
    }

    private struct Entry {
        let habit: Habit
        let related: String
    }

    private static func entry(
        _ id: String,
        _ name: String,
        _ question: String,
        _ category: String,
        _ related: String = "",
        detail: HabitDetail = .none,
        unit: String? = nil
    ) -> Entry {
        Entry(
            habit: Habit(id: id, name: name, question: question, category: category, detail: detail, unit: unit),
            related: related
        )
    }

    private static let entries: [Entry] = [
        entry("late-food", "Late food", "Ate within 3 hours of bed?", "Food", "dinner snack night meal", detail: .time),
        entry("insulin-first", "Insulin before eating", "Took insulin before eating?", "Food", "pre-bolus prebolus dose"),
        entry("skipped-meal", "Skipped a meal", "Skipped a meal?", "Food", "breakfast lunch dinner"),
        entry("high-carb", "High-carb meal", "Had a high-carb meal?", "Food", "pasta rice bread pizza"),
        entry("high-fat", "High-fat meal", "Had a high-fat meal?", "Food", "fried pizza cheese"),
        entry("ate-out", "Ate out", "Ate out?", "Food", "restaurant takeout delivery"),
        entry("fast-food", "Fast food", "Had fast food?", "Food", "burger fries takeout"),
        entry("dessert", "Dessert", "Had dessert?", "Food", "sweets sugar ice cream candy"),
        entry("snacked", "Snacked", "Snacked between meals?", "Food", "grazing"),
        entry("high-protein", "High protein", "Ate plenty of protein?", "Food", "meat eggs"),
        entry("fiber", "Fiber", "Ate plenty of fiber?", "Food", "vegetables fruit"),
        entry("fasted", "Fasted", "Fasted for 12 hours or more?", "Food", "intermittent fasting"),

        entry("alcohol", "Alcohol", "Had any alcohol?", "Drinks", "beer wine liquor drinking", detail: .amount, unit: "drinks"),
        entry("water", "Water", "Drank enough water?", "Drinks", "hydration hydrated"),
        entry("caffeine", "Caffeine", "Had any caffeine?", "Drinks", "coffee tea", detail: .time),
        entry("late-caffeine", "Late caffeine", "Had caffeine after 2 PM?", "Drinks", "coffee tea afternoon"),
        entry("soda-juice", "Soda or juice", "Had regular soda or juice?", "Drinks", "sugar sweet"),
        entry("energy-drink", "Energy drink", "Had an energy drink?", "Drinks", "caffeine"),

        entry("marijuana", "Marijuana", "Used marijuana?", "Substances and medicine", "cannabis weed thc edible"),
        entry("nicotine", "Nicotine", "Used nicotine?", "Substances and medicine", "vape tobacco cigarette"),
        entry("antihistamine", "Antihistamine", "Took an antihistamine?", "Substances and medicine", "allergy benadryl"),
        entry("pain-reliever", "Pain reliever", "Took a pain reliever?", "Substances and medicine", "ibuprofen advil tylenol"),
        entry("steroid", "Steroid medicine", "Took a steroid medicine?", "Substances and medicine", "prednisone cortisone"),
        entry("missed-medicine", "Missed a medicine", "Missed a medicine?", "Substances and medicine", "forgot pill dose"),

        entry("creatine", "Creatine", "Took creatine?", "Supplements"),
        entry("magnesium", "Magnesium", "Took magnesium?", "Supplements"),
        entry("melatonin", "Melatonin", "Took melatonin?", "Supplements", "sleep"),
        entry("vitamin-d", "Vitamin D", "Took vitamin D?", "Supplements"),
        entry("protein-powder", "Protein powder", "Had protein powder?", "Supplements", "shake whey"),
        entry("pre-workout", "Pre-workout", "Took pre-workout?", "Supplements", "caffeine gym"),

        entry("sick", "Felt sick", "Felt sick?", "Body", "ill cold flu fever"),
        entry("headache", "Headache", "Had a headache?", "Body", "migraine"),
        entry("sore", "Injury or soreness", "Felt injured or sore?", "Body", "pain muscle"),
        entry("stomach", "Upset stomach", "Had an upset stomach?", "Body", "nausea bloating"),
        entry("menstruation", "Menstruation", "Were you menstruating?", "Body", "period cycle"),
        entry("treated-low", "Treated a low", "Treated a low?", "Body", "hypo sugar tabs"),

        entry("stressed", "Stressed", "Felt stressed?", "Mind", "stress pressure"),
        entry("anxious", "Anxious", "Felt anxious?", "Mind", "anxiety worry"),
        entry("good-mood", "Good mood", "Were you in a good mood?", "Mind", "happy"),
        entry("meditated", "Meditated", "Meditated?", "Mind", "breathing mindfulness"),
        entry("deadline", "Exam or deadline", "Had an exam or deadline?", "Mind", "school work test"),
        entry("friends", "Time with friends", "Spent time with friends?", "Mind", "social family"),

        entry("travel", "Travel", "Traveled?", "Day and sleep", "flight plane drive jet lag"),
        entry("screens", "Screens in bed", "Used a screen in bed?", "Day and sleep", "phone tv"),
        entry("nap", "Nap", "Took a nap?", "Day and sleep", "sleep"),
        entry("shared-bed", "Shared a bed", "Shared a bed?", "Day and sleep", "partner pet"),
        entry("sauna", "Sauna or hot bath", "Used a sauna or hot bath?", "Day and sleep", "heat hot tub"),
        entry("cold-plunge", "Cold plunge", "Took a cold plunge?", "Day and sleep", "ice bath shower"),
        entry("worked-late", "Worked late", "Worked or studied late?", "Day and sleep", "school homework"),
        entry("walked-after", "Walked after eating", "Walked after eating?", "Day and sleep", "walk steps")
    ]
}
