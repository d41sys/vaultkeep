import Foundation

/// The characters a password may draw from. `required` sets must each contribute at least one character, and a set
/// named twice two; `allowed` is the rest of the pool (the effective pool is `allowed` plus every required character).
public struct PasswordOptions: Equatable, Sendable {
    public var length: Int
    public var required: [[Character]]
    public var allowed: [Character]
    /// Longest run of one repeated character, as in Apple's `max-consecutive`.
    public var maxConsecutive: Int?
    /// The sets are the usual ones and no rule of a site, so `choosing` may leave one out.
    private var hasUsualSets = false

    public init(length: Int, required: [[Character]], allowed: [Character] = [], maxConsecutive: Int? = nil) {
        self.length = length
        self.required = required
        self.allowed = allowed
        self.maxConsecutive = maxConsecutive
    }

    /// Every selected class is required. `excludeAmbiguous` drops characters that are easy to misread (`Il1|O0o`).
    public init(length: Int = 20, lowercase: Bool = true, uppercase: Bool = true, digits: Bool = true,
                symbols: Bool = true, excludeAmbiguous: Bool = false) {
        let classes: [(Bool, [Character])] = [
            (lowercase, PasswordCharacters.lower), (uppercase, PasswordCharacters.upper),
            (digits, PasswordCharacters.digits), (symbols, PasswordCharacters.special),
        ]
        let required = classes.filter(\.0).map { excludeAmbiguous ? PasswordCharacters.unambiguous($0.1) : $0.1 }
        self.init(length: length, required: required)
        hasUsualSets = true
    }

    /// The same without symbols or without look-alikes. Rules come first: a set they require stays as it is where
    /// nothing else of it would be left. `isKept` tells whether symbols are in or out as asked.
    public func choosing(symbols: Bool, lookAlikes: Bool) -> (options: PasswordOptions, isKept: Bool) {
        // Not only those that the app uses itself: a site's rules can bring others, such as a slash.
        let isSymbol = { (character: Character) in !character.isLetter && !character.isNumber }
        var result = self
        if !symbols {
            let without = { (set: [Character]) in set.filter { !isSymbol($0) } }
            let required = result.required.compactMap { set in
                let rest = without(set)
                return rest.isEmpty ? (hasUsualSets ? nil : set) : rest
            }
            let allowed = without(result.allowed)
            if !(required.isEmpty && allowed.isEmpty) { (result.required, result.allowed) = (required, allowed) }
        }
        if !lookAlikes {
            result.required = result.required.map(PasswordCharacters.unambiguous)
            result.allowed = PasswordCharacters.unambiguous(result.allowed)
        }
        let hasSymbols = (result.required.joined() + result.allowed).contains(where: isSymbol)
        return (result, hasSymbols == symbols)
    }
}

public enum PasswordCharacters {
    public static let lower = Array("abcdefghijklmnopqrstuvwxyz")
    public static let upper = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    public static let digits = Array("0123456789")
    /// Apple's password-rules `special` class without the space, which generated passwords never contain.
    public static let special = Array("-~!@#$%^&*_+=`|(){}[:;\"'<>,.?]")
    /// U+0021...U+007E. Space is printable but never generated.
    public static let asciiPrintable = (0x21...0x7E).map { Character(Unicode.Scalar(UInt8($0))) }
    public static let ambiguous = Set("Il1|O0o")

    /// The set without ambiguous characters, or unchanged if nothing else would remain.
    public static func unambiguous(_ set: [Character]) -> [Character] {
        let filtered = set.filter { !ambiguous.contains($0) }
        return filtered.isEmpty ? set : filtered
    }
}

public struct PassphraseOptions: Equatable, Sendable {
    public var wordCount: Int
    public var separator: String
    public var capitalize: Bool
    /// Appends one random digit to one random word.
    public var includeDigit: Bool

    public init(wordCount: Int = 6, separator: String = "-", capitalize: Bool = false, includeDigit: Bool = false) {
        self.wordCount = wordCount; self.separator = separator
        self.capitalize = capitalize; self.includeDigit = includeDigit
    }
}

/// Random passwords and passphrases. Every random choice is `Int.random(in:using:)`, which is free of modulo
/// bias, driven by `SystemRandomNumberGenerator` unless a generator is passed in.
public enum PasswordGenerator {
    /// The longest password and passphrase the generator returns. A longer request, such as a site's `minlength`,
    /// gets this many.
    public static let maxLength = 128
    public static let maxWords = 20

    public enum Failure: Error, Equatable {
        case invalidLength
        case emptyCharacterSet
        /// The constraints admit no password, e.g. more required sets than characters.
        case unsatisfiable
    }

    public static func password(_ options: PasswordOptions) throws(Failure) -> String {
        var rng = SystemRandomNumberGenerator()
        return try password(options, using: &rng)
    }

    /// Draws every character uniformly from the pool and rejects passwords that miss a required set, so the
    /// result is uniform over all valid passwords. With `maxConsecutive`, a character that would make the run too
    /// long is redrawn from the rest of the pool. Only when constraints are so tight that 1000 draws miss a
    /// required set does it pin one character of each required set to a random position instead.
    public static func password<R: RandomNumberGenerator>(_ options: PasswordOptions,
                                                          using rng: inout R) throws(Failure) -> String {
        guard options.length > 0 else { throw .invalidLength }
        let length = min(options.length, maxLength)
        let required = options.required.map { Array(Set($0)) }
        guard !required.contains(where: \.isEmpty) else { throw .emptyCharacterSet }
        let pool = Array(Set(options.allowed).union(required.joined())).sorted()
        guard !pool.isEmpty else { throw .emptyCharacterSet }
        guard required.count <= length else { throw .unsatisfiable }
        if let max = options.maxConsecutive, max < 1 || (pool.count == 1 && max < length) {
            throw .unsatisfiable
        }
        let requiredSets = Dictionary(required.map { (Set($0), 1) }, uniquingKeysWith: +)

        func isValid(_ chars: [Character]) -> Bool {
            guard requiredSets.allSatisfy({ set, count in chars.lazy.filter(set.contains).count >= count })
            else { return false }
            guard let max = options.maxConsecutive else { return true }
            var run = 0
            for (i, c) in chars.enumerated() {
                run = i > 0 && chars[i - 1] == c ? run + 1 : 1
                if run > max { return false }
            }
            return true
        }

        /// Left to right; `pinned` maps a position to the set it must draw from.
        func draw(pinned: [Int: [Character]]) -> [Character] {
            var chars: [Character] = []
            chars.reserveCapacity(length)
            for i in 0..<length {
                var candidates = pinned[i] ?? pool
                if let max = options.maxConsecutive, chars.count >= max,
                   let last = chars.last, chars.suffix(max).allSatisfy({ $0 == last }) {
                    let others = candidates.filter { $0 != last }
                    if !others.isEmpty { candidates = others }
                }
                chars.append(candidates[Int.random(in: 0..<candidates.count, using: &rng)])
            }
            return chars
        }

        for attempt in 0..<2000 {
            var pinned: [Int: [Character]] = [:]
            if attempt >= 1000 {
                var positions = Array(0..<length)
                positions.shuffle(using: &rng)
                pinned = Dictionary(uniqueKeysWithValues: zip(positions, required))
            }
            let chars = draw(pinned: pinned)
            if isValid(chars) { return String(chars) }
        }
        throw .unsatisfiable
    }

    public static func passphrase(_ options: PassphraseOptions = .init()) throws(Failure) -> String {
        var rng = SystemRandomNumberGenerator()
        return try passphrase(options, using: &rng)
    }

    /// About 10.3 bits of entropy per word (1296 words); the default six words give about 62 bits.
    public static func passphrase<R: RandomNumberGenerator>(_ options: PassphraseOptions,
                                                            using rng: inout R) throws(Failure) -> String {
        guard options.wordCount > 0 else { throw .invalidLength }
        var words = (0..<min(options.wordCount, maxWords)).map { _ in
            wordList[Int.random(in: 0..<wordList.count, using: &rng)]
        }
        if options.capitalize { words = words.map { $0.prefix(1).uppercased() + $0.dropFirst() } }
        if options.includeDigit {
            words[Int.random(in: 0..<words.count, using: &rng)] += String(Int.random(in: 0...9, using: &rng))
        }
        return words.joined(separator: options.separator)
    }

    /// EFF Short Wordlist 1 (1296 words, each with a unique three-character prefix), by the Electronic Frontier
    /// Foundation, https://www.eff.org/dice, licensed under CC BY 3.0 US
    /// (https://creativecommons.org/licenses/by/3.0/us/). Used unmodified.
    public static let wordList: [String] = effShortWordlist.split(whereSeparator: \.isWhitespace).map(String.init)
}

/// Apple's password rules (the `passwordrules` HTML attribute, `UITextInputPasswordRules`, `ASPasswordRules`), e.g.
/// `required: lower; required: upper; required: digit; allowed: [-().&@?'#,/"+]; minlength: 20; maxlength: 30;`.
///
/// Property and class names are case-insensitive; unknown properties and classes are ignored. Repeated
/// properties combine the way Apple's generator does: `required` accumulates, `allowed` unions, `minlength`
/// takes the largest, `maxlength` and `max-consecutive` the smallest. `unicode` and `ascii-printable` both map to
/// printable ASCII, since generated passwords are ASCII only.
public struct PasswordRules: Equatable, Sendable {
    /// One entry per `required:` property: the union of the classes it lists.
    public var required: [[Character]] = []
    public var allowed: [Character] = []
    public var minLength: Int?
    public var maxLength: Int?
    public var maxConsecutive: Int?

    public init(required: [[Character]] = [], allowed: [Character] = [], minLength: Int? = nil,
                maxLength: Int? = nil, maxConsecutive: Int? = nil) {
        self.required = required; self.allowed = allowed
        self.minLength = minLength; self.maxLength = maxLength; self.maxConsecutive = maxConsecutive
    }

    public init(parsing text: String) {
        var scanner = RulesScanner(Array(text))
        var allowed = Set<Character>()
        while let (name, values) = scanner.nextProperty() {
            switch name {
            case "required":
                let set = values.compactMap(\.characters).reduce(into: Set<Character>()) { $0.formUnion($1) }
                if !set.isEmpty { required.append(set.sorted()) }
            case "allowed":
                for v in values { allowed.formUnion(v.characters ?? []) }
            case "minlength":
                if let n = values.first?.integer, n > 0 { minLength = Swift.max(minLength ?? n, n) }
            case "maxlength":
                if let n = values.first?.integer, n > 0 { maxLength = Swift.min(maxLength ?? n, n) }
            case "max-consecutive":
                if let n = values.first?.integer, n > 0 { maxConsecutive = Swift.min(maxConsecutive ?? n, n) }
            default:
                break
            }
        }
        self.allowed = allowed.sorted()
    }

    /// Generator options: `preferredLength` clamped into `minlength...maxlength` (the maximum wins if the two
    /// conflict). With neither `required` nor `allowed`, the pool is printable ASCII, per Apple's rules.
    public func options(preferredLength: Int = 20, excludeAmbiguous: Bool = false) -> PasswordOptions {
        var length = preferredLength
        if let minLength { length = Swift.max(length, minLength) }
        if let maxLength { length = Swift.min(length, maxLength) }
        let filter = { (set: [Character]) in excludeAmbiguous ? PasswordCharacters.unambiguous(set) : set }
        let allowed = required.isEmpty && allowed.isEmpty ? PasswordCharacters.asciiPrintable : allowed
        return PasswordOptions(length: length, required: required.map(filter), allowed: filter(allowed),
                               maxConsecutive: maxConsecutive)
    }

    /// The options for a password on a web page that states these rules. A page is not trusted to weaken a
    /// password: nil, meaning the rules are to be ignored, when they would lead below 8 characters or 10 different
    /// characters. When they name so many required sets that these would decide more than half of the password,
    /// only the sets are ignored: the length limits hold, with the usual classes. Without `required` and `allowed`
    /// the usual classes are used too.
    public func pageOptions(preferredLength: Int) -> (options: PasswordOptions, setsIgnored: Bool)? {
        var options = optionsWithUsualClasses(preferredLength: preferredLength)
        options.length = min(options.length, PasswordGenerator.maxLength)
        guard options.length >= 8 else { return nil }
        return Self.withinPageLimits(options)
    }

    /// The options for a password on a listed site, whose entry these rules are. The list wins over the page, and is
    /// trusted to go below what a page may ask for. Where it says nothing, the page's rules hold: its minimum length and
    /// longest run, its maximum length, from 8 characters up and not below the listed minimum, and its character
    /// classes, as far as a page's classes are trusted. `pageIgnored` tells that one of these was refused.
    public func listedOptions(preferredLength: Int,
                              page: PasswordRules) -> (options: PasswordOptions, pageIgnored: Bool) {
        var rules = self
        var ignored = false
        if maxLength == nil, let n = page.maxLength {
            if n >= Swift.max(8, minLength ?? 8) { rules.maxLength = n } else { ignored = true }
        }
        rules.minLength = minLength ?? page.minLength.map { Swift.min($0, PasswordGenerator.maxLength) }
        rules.maxConsecutive = maxConsecutive ?? page.maxConsecutive
        let takesPageClasses = required.isEmpty && allowed.isEmpty && !(page.required.isEmpty && page.allowed.isEmpty)
        if takesPageClasses { (rules.required, rules.allowed) = (page.required, page.allowed) }
        let options = rules.optionsWithUsualClasses(preferredLength: preferredLength)
        guard takesPageClasses else { return (options, ignored) }
        guard let bounded = Self.withinPageLimits(options) else {
            rules.required = []
            rules.allowed = []
            return (rules.optionsWithUsualClasses(preferredLength: preferredLength), true)
        }
        return (bounded.options, ignored || bounded.setsIgnored)
    }

    /// `options`, but rules that name no characters get the usual classes, each required.
    private func optionsWithUsualClasses(preferredLength: Int) -> PasswordOptions {
        let options = self.options(preferredLength: preferredLength)
        guard required.isEmpty && allowed.isEmpty else { return options }
        return Self.usualOptions(length: options.length, maxConsecutive: maxConsecutive)
    }

    private static func usualOptions(length: Int, maxConsecutive: Int?) -> PasswordOptions {
        var usual = PasswordOptions(length: length)
        usual.maxConsecutive = maxConsecutive
        return usual
    }

    /// What a page may ask of the characters: nil below 10 different ones, and the usual classes instead of its
    /// required sets when these are too many for the length.
    private static func withinPageLimits(_ options: PasswordOptions) -> (options: PasswordOptions, setsIgnored: Bool)? {
        // A set named twice asks for nothing more.
        let sets = Set(options.required.map(Set.init))
        let pool = sets.reduce(into: Set(options.allowed)) { $0.formUnion($1) }
        guard pool.count >= 10 else { return nil }
        guard sets.count <= options.length / 2 else {
            return (usualOptions(length: options.length, maxConsecutive: options.maxConsecutive), true)
        }
        var options = options
        options.required = sets.map(Array.init)
        return (options, false)
    }
}

/// What Apple's list of site rules, a copy of which is built in, says about one domain.
public struct ListedPasswordRules: Decodable, Sendable {
    public var rules: String
    /// Set where the rules hold for the listed domain only, not for its subdomains.
    public var exactDomainOnly: Bool?

    enum CodingKeys: String, CodingKey {
        case rules = "password-rules"
        case exactDomainOnly = "exact-domain-match-only"
    }

    /// The built-in list by domain. Read when first asked for; the tests read every entry of it.
    public static let bundled = try! JSONDecoder().decode([String: ListedPasswordRules].self,
                                                          from: Data(PasswordRulesList.json.utf8))
}

extension PasswordRules {
    /// The rules listed for the site of the page at `url`, those of the closest listed domain: the page's host itself
    /// or one it is a subdomain of. Nil if there is none. Unlike a page's own rules these are trusted as they are.
    public static func listed(for url: String,
                              in list: [String: ListedPasswordRules] = ListedPasswordRules.bundled) -> PasswordRules? {
        guard let host = URLMatcher.site(url)?.host else { return nil }
        var domain = Substring(host)
        while true {
            if let entry = list[String(domain)], entry.exactDomainOnly != true || domain.startIndex == host.startIndex {
                return PasswordRules(parsing: entry.rules)
            }
            guard let dot = domain.firstIndex(of: ".") else { return nil }
            domain = domain[domain.index(after: dot)...]
        }
    }
}

private struct RulesScanner {
    enum Value {
        case identifier(String)
        case custom(Set<Character>)

        var characters: Set<Character>? {
            switch self {
            case .custom(let set): set
            case .identifier(let name):
                switch name {
                case "upper": Set(PasswordCharacters.upper)
                case "lower": Set(PasswordCharacters.lower)
                case "digit": Set(PasswordCharacters.digits)
                case "special": Set(PasswordCharacters.special)
                case "ascii-printable", "unicode": Set(PasswordCharacters.asciiPrintable)
                default: nil
                }
            }
        }

        var integer: Int? { if case .identifier(let s) = self { Int(s) } else { nil } }
    }

    let chars: [Character]
    var i = 0

    init(_ chars: [Character]) { self.chars = chars }

    /// The next `name: value, value` pair, skipping malformed properties. Nil at the end of input.
    mutating func nextProperty() -> (String, [Value])? {
        while i < chars.count {
            skip { $0.isWhitespace || $0 == ";" }
            let name = take { $0 != ":" && $0 != ";" }.lowercased().trimmingCharacters(in: .whitespaces)
            guard i < chars.count, chars[i] == ":" else { continue }
            i += 1
            var values: [Value] = []
            while i < chars.count, chars[i] != ";" {
                skip { $0.isWhitespace || $0 == "," }
                guard i < chars.count, chars[i] != ";" else { break }
                if chars[i] == "[" {
                    i += 1
                    values.append(.custom(customClass()))
                } else {
                    let token = take { !$0.isWhitespace && $0 != "," && $0 != ";" }.lowercased()
                    values.append(.identifier(token))
                }
            }
            if !name.isEmpty { return (name, values) }
        }
        return nil
    }

    /// Characters up to the closing `]`. A `]` directly followed by another `]` is a literal (`[abc]]`).
    /// Only printable ASCII other than space is kept.
    private mutating func customClass() -> Set<Character> {
        var set = Set<Character>()
        while i < chars.count {
            let c = chars[i]
            i += 1
            if c == "]" {
                guard i < chars.count, chars[i] == "]" else { break }
                i += 1
                set.insert("]")
                break
            }
            if let ascii = c.asciiValue, (0x21...0x7E).contains(ascii) { set.insert(c) }
        }
        return set
    }

    private mutating func skip(while predicate: (Character) -> Bool) {
        while i < chars.count, predicate(chars[i]) { i += 1 }
    }

    private mutating func take(while predicate: (Character) -> Bool) -> String {
        let start = i
        skip(while: predicate)
        return String(chars[start..<i])
    }
}

private let effShortWordlist = """
acid acorn acre acts afar affix aged agent agile aging agony ahead aide aids aim ajar alarm alias alibi alien
alike alive aloe aloft aloha alone amend amino ample amuse angel anger angle ankle apple april apron aqua
area arena argue arise armed armor army aroma array arson art ashen ashes atlas atom attic audio avert avoid
awake award awoke axis bacon badge bagel baggy baked baker balmy banjo barge barn bash basil bask batch bath
baton bats blade blank blast blaze bleak blend bless blimp blink bloat blob blog blot blunt blurt blush boast
boat body boil bok bolt boned boney bonus bony book booth boots boss botch both boxer breed bribe brick bride
brim bring brink brisk broad broil broke brook broom brush buck bud buggy bulge bulk bully bunch bunny bunt
bush bust busy buzz cable cache cadet cage cake calm cameo canal candy cane canon cape card cargo carol carry
carve case cash cause cedar chain chair chant chaos charm chase cheek cheer chef chess chest chew chief chili
chill chip chomp chop chow chuck chump chunk churn chute cider cinch city civic civil clad claim clamp clap
clash clasp class claw clay clean clear cleat cleft clerk click cling clink clip cloak clock clone cloth
cloud clump coach coast coat cod coil coke cola cold colt coma come comic comma cone cope copy coral cork
cost cot couch cough cover cozy craft cramp crane crank crate crave crawl crazy creme crepe crept crib cried
crisp crook crop cross crowd crown crumb crush crust cub cult cupid cure curl curry curse curve curvy cushy
cut cycle dab dad daily dairy daisy dance dandy darn dart dash data date dawn deaf deal dean debit debt debug
decaf decal decay deck decor decoy deed delay denim dense dent depth derby desk dial diary dice dig dill dime
dimly diner dingy disco dish disk ditch ditzy dizzy dock dodge doing doll dome donor donut dose dot dove down
dowry doze drab drama drank draw dress dried drift drill drive drone droop drove drown drum dry duck duct
dude dug duke duo dusk dust duty dwarf dwell eagle early earth easel east eaten eats ebay ebony ebook echo
edge eel eject elbow elder elf elk elm elope elude elves email emit empty emu enter entry envoy equal erase
error erupt essay etch evade even evict evil evoke exact exit fable faced fact fade fall false fancy fang fax
feast feed femur fence fend ferry fetal fetch fever fiber fifth fifty film filth final finch fit five flag
flaky flame flap flask fled flick fling flint flip flirt float flock flop floss flyer foam foe fog foil folic
folk food fool found fox foyer frail frame fray fresh fried frill frisk from front frost froth frown froze
fruit gag gains gala game gap gas gave gear gecko geek gem genre gift gig gills given giver glad glass glide
gloss glove glow glue goal going golf gong good gooey goofy gore gown grab grain grant grape graph grasp
grass grave gravy gray green greet grew grid grief grill grip grit groom grope growl grub grunt guide gulf
gulp gummy guru gush gut guy habit half halo halt happy harm hash hasty hatch hate haven hazel hazy heap heat
heave hedge hefty help herbs hers hub hug hula hull human humid hump hung hunk hunt hurry hurt hush hut ice
icing icon icy igloo image ion iron islam issue item ivory ivy jab jam jaws jazz jeep jelly jet jiffy job jog
jolly jolt jot joy judge juice juicy july jumbo jump junky juror jury keep keg kept kick kilt king kite kitty
kiwi knee knelt koala kung ladle lady lair lake lance land lapel large lash lasso last latch late lazy left
legal lemon lend lens lent level lever lid life lift lilac lily limb limes line lint lion lip list lived
liver lunar lunch lung lurch lure lurk lying lyric mace maker malt mama mango manor many map march mardi
marry mash match mate math moan mocha moist mold mom moody mop morse most motor motto mount mouse mousy mouth
move movie mower mud mug mulch mule mull mumbo mummy mural muse music musky mute nacho nag nail name nanny
nap navy near neat neon nerd nest net next niece ninth nutty oak oasis oat ocean oil old olive omen onion
only ooze opal open opera opt otter ouch ounce outer oval oven owl ozone pace pagan pager palm panda panic
pants panty paper park party pasta patch path patio payer pecan penny pep perch perky perm pest petal petri
petty photo plank plant plaza plead plot plow pluck plug plus poach pod poem poet pogo point poise poker
polar polio polka polo pond pony poppy pork poser pouch pound pout power prank press print prior prism prize
probe prong proof props prude prune pry pug pull pulp pulse puma punch punk pupil puppy purr purse push putt
quack quake query quiet quill quilt quit quota quote rabid race rack radar radio raft rage raid rail rake
rally ramp ranch range rank rant rash raven reach react ream rebel recap relax relay relic remix repay repel
reply rerun reset rhyme rice rich ride rigid rigor rinse riot ripen rise risk ritzy rival river roast robe
robin rock rogue roman romp rope rover royal ruby rug ruin rule runny rush rust rut sadly sage said saint
salad salon salsa salt same sandy santa satin sauna saved savor sax say scale scam scan scare scarf scary
scoff scold scoop scoot scope score scorn scout scowl scrap scrub scuba scuff sect sedan self send sepia
serve set seven shack shade shady shaft shaky sham shape share sharp shed sheep sheet shelf shell shine shiny
ship shirt shock shop shore shout shove shown showy shred shrug shun shush shut shy sift silk silly silo sip
siren sixth size skate skew skid skier skies skip skirt skit sky slab slack slain slam slang slash slate slaw
sled sleek sleep sleet slept slice slick slimy sling slip slit slob slot slug slum slurp slush small smash
smell smile smirk smog snack snap snare snarl sneak sneer sniff snore snort snout snowy snub snuff speak
speed spend spent spew spied spill spiny spoil spoke spoof spool spoon sport spot spout spray spree spur
squad squat squid stack staff stage stain stall stamp stand stank stark start stash state stays steam steep
stem step stew stick sting stir stock stole stomp stony stood stool stoop stop storm stout stove straw stray
strut stuck stud stuff stump stung stunt suds sugar sulk surf sushi swab swan swarm sway swear sweat sweep
swell swept swim swing swipe swirl swoop swore syrup tacky taco tag take tall talon tamer tank taper taps
tarot tart task taste tasty taunt thank thaw theft theme thigh thing think thong thorn those throb thud thumb
thump thus tiara tidal tidy tiger tile tilt tint tiny trace track trade train trait trap trash tray treat
tree trek trend trial tribe trick trio trout truce truck trump trunk try tug tulip tummy turf tusk tutor tutu
tux tweak tweet twice twine twins twirl twist uncle uncut undo unify union unit untie upon upper urban used
user usher utter value vapor vegan venue verse vest veto vice video view viral virus visa visor vixen vocal
voice void volt voter vowel wad wafer wager wages wagon wake walk wand wasp watch water wavy wheat whiff
whole whoop wick widen widow width wife wifi wilt wimp wind wing wink wipe wired wiry wise wish wispy wok
wolf womb wool woozy word work worry wound woven wrath wreck wrist xerox yahoo yam yard year yeast yelp yield
yo-yo yodel yoga yoyo yummy zebra zero zesty zippy zone zoom
"""
