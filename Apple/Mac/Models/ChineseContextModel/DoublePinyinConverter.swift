import Foundation

/// Exact zero-collision 2-key double-pinyin translator to Xiaohe (`flypy`) codes so the
/// unified decoder covers all 6 double-pinyin layouts (Flypy, ZRM, MSPY, ABC, PYJJ, ST)
/// at zero additional model size.
enum DoublePinyinConverter {
    enum Scheme: Int32, Sendable {
        case flypy = 1
        case mspy = 2
        case zrm = 3
        case abc = 4
        case pyjj = 5
        case st = 6

        var usesSemicolon: Bool {
            self == .mspy || self == .st
        }
    }

    private struct AlternateScheme {
        let translations: [String: String]
        private let pairs: [UInt32]

        init(_ packed: String) {
            let bytes = Array(packed.utf8)
            var translations = [String: String](minimumCapacity: bytes.count / 4)
            var pairs = Array(repeating: UInt32(0), count: 27)
            var index = 0
            while index + 3 < bytes.count {
                let key = String(decoding: bytes[index..<(index + 2)], as: UTF8.self)
                translations[key] = String(decoding: bytes[(index + 2)..<(index + 4)], as: UTF8.self)
                let first = Self.keyIndex(bytes[index])
                let second = Self.keyIndex(bytes[index + 1])
                pairs[first] |= UInt32(1) << second
                index += 4
            }
            self.translations = translations
            self.pairs = pairs
        }

        private static func keyIndex(_ byte: UInt8) -> Int {
            byte == 59 ? 26 : Int(byte) - 97
        }

        func allows(_ first: UInt8, _ second: UInt8) -> Bool {
            pairs[Self.keyIndex(first)] & (UInt32(1) << Self.keyIndex(second)) != 0
        }
    }

    private static let zrm = AlternateScheme("aaaaahahaiaiajanakaoalaiananaoaobababcbnbfbfbgbgbhbhbibibjbjbkbcblbdbmbmbnbbbobobububxbpbybkbzbwcacacbczcececfcfcgcgchchcicicjcjckccclcdcococpcycrcrcscscucucvcvdadadbdzdcdndededfdfdgdgdhdhdididjdjdkdcdldddmdmdododpdydqdqdrdrdsdsdududvdvdwdxdxdpdydkdzdweeeeefenegegeieienenererezeifafafbfzfcfnfffffgfgfhfhfjfjfofofufufzfwgagagbgzgdglgegegfgfggggghghgjgjgkgcglgdgogogpgygrgrgsgsgugugvgvgwgxgygkgzgwhahahbhzhdhlhehehfhfhghghhhhhjhjhkhchlhdhohohphyhrhrhshshuhuhvhvhwhxhyhkhzhwiaiaibizidilieieififigigihihiiiiijijikicilidioioipiyiririsisiuiuiviviwixiyikjcjnjdjljijijmjmjnjbjpjyjqjqjrjrjsjsjtjtjujujvjujwjxjxjpjyjkkakakbkzkdklkekekfkfkgkgkhkhkjkjkkkcklkdkokokpkykrkrkskskukukvkvkwkxkykkkzkwlalalblzlclnldlllelelflflglglhlhlililjljlklcllldlmlmlnlblololplylqlqlrlrlslsltltlululvlvlwlxlxlplylklzlwmamambmzmcmnmememfmfmgmgmhmhmimimjmjmkmcmlmdmmmmmnmbmomomqmqmumumxmpmymkmzmwnananbnzncnnndnlnenenfnfngngnhnhnininjnjnkncnlndnmnmnnnbnononqnqnrnrnsnsntntnununvnvnxnpnynknznwobouooooououpapapbpzpcpnpfpfpgpgphphpipipjpjpkpcplpdpmpmpnpbpopopupupxpppypkpzpwqcqnqdqlqiqiqmqmqnqbqpqyqqqqqrqrqsqsqtqtququqvquqwqxqxqpqyqkrbrzrererfrfrgrgrhrhririrjrjrkrcrororpryrrrrrsrsrururvrvrwrxsasasbszsesesfsfsgsgshshsisisjsjskscslsdsosospsysrsrsssssususvsvtatatbtztctntetetgtgththtititjtjtktctltdtmtmtototptytrtrtststututvtvtxtptytktztwuauaubuzudulueueufufuguguhuhuiuiujujukuculuduououpuyururuuuuuvuvuwuxuyukuzuwvavavbvzvdvlvevevfvfvgvgvhvhvivivjvjvkvcvlvdvovovpvyvrvrvsvsvuvuvvvvvwvxvyvkvzvwwawawfwfwgwgwhwhwjwjwlwdwowowuwuwzwwxcxnxdxlxixixmxmxnxbxpxyxqxqxrxrxsxsxtxtxuxuxvxuxwxxxxxpxyxkyayaybyzyeyeyhyhyiyiyjyjykycynybyoyoypyyyryrysysytytyuyuyvyuyyykzazazbzzzezezfzfzgzgzhzhzizizjzjzkzczlzdzozozpzyzrzrzszszuzuzvzvzzzw")
    private static let mspy = AlternateScheme("aaaaahahajanakaoalaib;bkbababcbnbfbfbgbgbhbhbibibjbjbkbcblbdbmbmbnbbbobobububxbpbzbwcacacbczcececfcfcgcgchchcicicjcjckccclcdcococpcycrcrcscscucucvcvd;dkdadadbdzdcdndededfdfdgdgdhdhdididjdjdkdcdldddmdmdododpdydqdqdrdrdsdsdududvdvdwdxdxdpdzdweeeeefenegegererezeifafafbfzfcfnfffffgfgfhfhfjfjfofofufufzfwgagagbgzgdglgegegfgfggggghghgjgjgkgcglgdgogogpgygrgrgsgsgugugvgvgwgxgygkgzgwhahahbhzhdhlhehehfhfhghghhhhhjhjhkhchlhdhohohphyhrhrhshshuhuhvhvhwhxhyhkhzhwiaiaibizidilieieififigigihihiiiiijijikicilidioioipiyiririsisiuiuiviviwixiyikj;jkjcjnjdjljijijmjmjnjbjpjyjqjqjrjrjsjsjtjtjujujvjtjwjxjxjpjyjukakakbkzkdklkekekfkfkgkgkhkhkjkjkkkcklkdkokokpkykrkrkskskukukvkvkwkxkykkkzkwl;lklalalblzlclnldlllelelflflglglhlhlililjljlklcllldlmlmlnlblololplylqlqlrlrlslsltltlululvltlwlxlxlplylvlzlwm;mkmamambmzmcmnmememfmfmgmgmhmhmimimjmjmkmcmlmdmmmmmnmbmomomqmqmumumxmpmzmwn;nknananbnzncnnndnlnenenfnfngngnhnhnininjnjnkncnlndnmnmnnnbnononqnqnrnrnsnsntntnununvntnxnpnynvnznwoaaaobouoeeeofenogegohahojanokaoolaiooooorerououozeip;pkpapapbpzpcpnpfpfpgpgphphpipipjpjpkpcplpdpmpmpnpbpopopupupxpppzpwq;qkqcqnqdqlqiqiqmqmqnqbqpqyqqqqqrqrqsqsqtqtququqvqtqwqxqxqpqyqurbrzrererfrfrgrgrhrhririrjrjrkrcrororpryrrrrrsrsrururvrvrwrxsasasbszsesesfsfsgsgshshsisisjsjskscslsdsosospsysrsrsssssususvsvt;tktatatbtztctntetetgtgththtititjtjtktctltdtmtmtototptytrtrtststututvtvtxtptztwuauaubuzudulueueufufuguguhuhuiuiujujukuculuduououpuyururuuuuuvuvuwuxuyukuzuwvavavbvzvdvlvevevfvfvgvgvhvhvivivjvjvkvcvlvdvovovpvyvrvrvsvsvuvuvvvvvwvxvyvkvzvwwawawfwfwgwgwhwhwjwjwlwdwowowuwuwzwwx;xkxcxnxdxlxixixmxmxnxbxpxyxqxqxrxrxsxsxtxtxuxuxvxtxwxxxxxpxyxuy;ykyayaybyzyeyeyhyhyiyiyjyjykycynybyoyoypyyyryrysysytytyuyuyvytyyyuzazazbzzzezezfzfzgzgzhzhzizizjzjzkzczlzdzozozpzyzrzrzszszuzuzvzvzzzw")
    private static let abc = AlternateScheme("aavaabvzacvkadvxaeveafvfagvgahvhaiviajvjakvcalvdamvvanvyaovoapvraqvwasvsatvlauvubababcbbbfbfbgbgbhbhbibibjbjbkbcblbdbobobqbwbububwbmbxbpbybkbzbncacacbczcececfcfcgcgchchcicicjcjckccclcdcmcvcncycococpcrcscscucudadadbdzdddxdededfdfdgdgdhdhdididjdjdkdcdldddmdvdndydododpdrdqdwdrdqdsdsdududwdmdxdpdydkdzdneaiaebizecikedixeeieefifegigehiheiiiejijekicelidemiveniyeoioepiresisetileuiufafafbfzfffffgfgfhfhfjfjfofofqfwfufufzfngagagbgzgcgkgdgxgegegfgfggggghghgjgjgkgcglgdgmgvgngygogogpgrgqgwgsgsgtglguguhahahbhzhchkhdhxhehehfhfhghghhhhhjhjhkhchlhdhmhvhnhyhohohphrhqhwhshshthlhuhujcjbjdjxjijijmjtjnjyjpjrjrjqjsjsjtjljujujvjujwjmjxjpjyjkjzjnkakakbkzkckkkdkxkekekfkfkgkgkhkhkjkjkkkcklkdkmkvknkykokokpkrkqkwksksktklkukulalalblzlclbldlxlelelflflglglhlhlililjljlklcllldlmltlnlylololplrlqlwlrlqlslsltlllululvlvlwlmlxlplylklzlnmamambmzmcmbmememfmfmgmgmhmhmimimjmjmkmcmlmdmomomqmwmrmqmumumwmmmxmpmymkmzmnnananbnzncnbnenenfnfngngnhnhnininjnjnkncnlndnmntnononpnrnqnwnrnqnsnsntnlnununvnvnwnmnxnpnynknznnoaaaobouoeeeofenogegohahojanokaoolaioooooqeiorerpapapbpzpcpbpfpfpgpgphphpipipjpjpkpcplpdpopopqpwpupupwpmpxpppypkpzpnqcqbqdqxqiqiqmqtqnqyqpqrqrqqqsqsqtqlququqvquqwqmqxqpqyqkqzqnrbrzrdrxrererfrfrgrgrhrhririrjrjrkrcrmrvrnryrororprrrsrsrurusasasbszsesesfsfsgsgshshsisisjsjskscslsdsmsvsnsysosospsrsssssusutatatbtztetetgtgththtititjtjtktctltdtmtvtntytototptrtqtwtststututwtmtxtptytktztnvauavbuzvcukvduxveuevfufvgugvhuhviuivjujvkucvludvmuvvnuyvouovpurvquwvtulvuuuwawawfwfwgwgwhwhwjwjwlwdwowowqwwwuwuxcxbxdxxxixixmxtxnxyxpxrxrxqxsxsxtxlxuxuxvxuxwxmxxxpxyxkxzxnyayaybyzycybyeyeyhyhyiyiyjyjykycymytynyyyoyoypyrysysyuyuyvyuyyykzazazbzzzezezfzfzgzgzhzhzizizjzjzkzczlzdzmzvznzyzozozpzrzqzwzszszuzu")
    private static let pyjj = AlternateScheme("aaaaadaoafanagahasaibababdbcbfbjbgbhbibibjbmbkbnblbbbmbpbobobqbkbrbfbsbdbtbgbububwbwcacacccrcdcccececfcjcgchcicicococpczcrcfcscdctcgcucucvcvcycsczcydadadbdxdcdrdddcdededfdjdgdhdididjdmdkdndmdpdndqdododpdzdqdkdrdfdsdddtdgdududvdvdwdwdydsdzdyeeeeeqererenetegeweifafafffjfgfhfkfnfofofpfzfrffftfgfufufwfwgagagbgxgcgrgdgcgegegfgjggghghglgogogpgzgrgfgsgdgtgggugugvgvgwgwgxgkgygsgzgyhahahbhxhchrhdhchehehfhjhghhhhhlhohohphzhrhfhshdhthghuhuhvhvhwhwhxhkhyhshzhyiauaibuxicuriducieueifujiguhihuliiuiiouoipuzirufisuditugiuuuivuviwuwixukizuyjbjxjcjrjhjljijijjjmjkjnjljbjmjpjnjqjqjkjujujvjujxjtjyjsjzjykakakbkxkckrkdkckekekfkjkgkhkhklkokokpkzkrkfkskdktkgkukukvkvkwkwkxkkkykskzkylalalblxlclrldlclelelfljlglhlhlllililjlmlklnlllblmlplnlqlololplzlqlklrlflsldltlglululvlvlwlwlxltlylslzlymamamdmcmememfmjmgmhmimimjmmmkmnmlmbmmmpmnmqmomompmzmqmkmrmfmsmdmtmgmumumwmwnanancnrndncnenenfnjngnhnhnlnininjnmnknnnlnbnmnpnnnqnononpnznqnknrnfnsndntngnununvnvnwnwnxntnynsoaaaodaooeeeofanogahooooopouoqerorenosaiotegououoweipapapdpcpfpjpgphpipipjpmpkpnplpbpmpppopopppzpqpkprpfpspdptpgpupupwpwqbqxqcqrqhqlqiqiqjqmqkqnqlqbqmqpqnqqqqqkququqvquqxqtqyqsqzqyrbrxrcrrrdrcrererfrjrgrhririrororprzrrrfrtrgrururvrvryrsrzrysasascsrsdscsesesfsjsgshsisisosospszsrsfsssdstsgsususvsvsyssszsytatatctrtdtctetetftjtgthtititjtmtktntmtptototptztqtktstdtttgtututvtvtwtwtytstztyuaiaubixucirudicueieufijugihuhiluiiiuoioupizurifusidutiguuiuuvivuxikuyisuziyvavavbvxvcvrvdvcvevevfvjvgvhvhvlvivivovovpvzvrvfvsvdvtvgvuvuvvvvvwvwvxvkvyvsvzvywawawfwjwgwhwowowrwfwswdwtwgwuwuwwwwxbxxxcxrxhxlxixixjxmxkxnxlxbxmxpxnxqxqxkxuxuxvxuxxxtxyxsxzxyyayaycyrydycyeyeyfyjygyhyiyiylybyoyoypyzyqykyuyuyvyuyxytyyysyzyyzazazczrzdzczezezfzjzgzhzizizozozpzzzrzfzszdztzgzuzuzvzvzwzwzyzszzzy")
    private static let st = AlternateScheme("aavaabvxacvradvcaeveafvjagvhahvlaiviaovoapvzarvfasvdatvgauvuavvvawvwaxvkayvsazvyb;bkbababdbcbfbjbgbhbibibjbmbkbnblbbbmbpbobobrbfbsbdbtbgbububwbwcacacccrcdcccececfcjcgchcicicococpczcrcfcscdctcgcucucvcvcycsczcyd;dkdadadbdxdcdrdddcdededfdjdgdhdididjdmdkdndmdpdndqdododpdzdrdfdsdddtdgdududvdvdwdwdydsdzdyfafafffjfgfhfkfnfofofpfzfrffftfgfufufwfwgagagbgxgcgrgdgcgegegfgjggghghglgogogpgzgrgfgsgdgtgggugugvgvgwgwgxgkgygsgzgyhahahbhxhchrhdhchehehfhjhghhhhhlhohohphzhrhfhshdhthghuhuhvhvhwhwhxhkhyhshzhyiauaibuxicuriducieueifujiguhihuliiuiiouoipuzirufisuditugiuuuivuviwuwixukizuyj;jkjbjxjcjrjhjljijijjjmjkjnjljbjmjpjnjqjujujvjtjxjujyjsjzjykakakbkxkckrkdkckekekfkjkgkhkhklkokokpkzkrkfkskdktkgkukukvkvkwkwkxkkkykskzkyl;lklalalblxlclrldlclelelfljlglhlhlllililjlmlklnlllblmlplnlqlololplzlrlflsldltlglululvltlwlwlxlvlylslzlym;mkmamamdmcmememfmjmgmhmimimjmmmkmnmlmbmmmpmnmqmomompmzmrmfmsmdmtmgmumumwmwn;nknanancnrndncnenenfnjngnhnhnlnininjnmnknnnlnbnmnpnnnqnononpnznrnfnsndntngnununvntnwnwnxnvnynsoaaaodaooeeeofanogahooooopouoqerorenosaiotegoweip;pkpapapdpcpfpjpgphpipipjpmpkpnplpbpmpppopopppzprpfpspdptpgpupupwpwq;qkqbqxqcqrqhqlqiqiqjqmqkqnqlqbqmqpqnqqququqvqtqxquqyqsqzqyrbrxrcrrrdrcrererfrjrgrhririrororprzrrrfrtrgrururvrvryrsrzrysasascsrsdscsesesfsjsgshsisisosospszsrsfsssdstsgsususvsvsyssszsyt;tktatatctrtdtctetetftjtgthtititjtmtktntmtptototptztstdtttgtututvtvtwtwtytstztyuaiaubixucirudicueieufijugihuhiluiiiuoioupizurifusidutiguuiuuvivuxikuyisuziywawawfwjwgwhwowowrwfwswdwtwgwuwuwwwwx;xkxbxxxcxrxhxlxixixjxmxkxnxlxbxmxpxnxqxuxuxvxtxxxuxyxsxzxyy;ykyayaycyrydycyeyeyfyjygyhyiyiylybyoyoypyzyuyuyvytyxyuyyysyzyyzazazczrzdzczezezfzjzgzhzizizozozpzzzrzfzszdztzgzuzuzvzvzwzwzyzszzzy")

    private static func alternateScheme(for scheme: Scheme) -> AlternateScheme? {
        switch scheme {
        case .flypy: return nil
        case .zrm: return zrm
        case .mspy: return mspy
        case .abc: return abc
        case .pyjj: return pyjj
        case .st: return st
        }
    }

    /// Translate a double-pinyin keystream (`scheme`) into Xiaohe (`flypy`) keys.
    /// Returns `raw` unchanged for Xiaohe; returns `nil` if any 2-key pair is invalid.
    static func toFlypy(raw: String, scheme: Scheme) -> String? {
        let lowered = raw.lowercased()
        if scheme == .flypy {
            guard lowered.utf8.count >= 2, lowered.utf8.count.isMultiple(of: 2),
                  lowered.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
            return lowered
        }
        guard let table = alternateScheme(for: scheme)?.translations else { return nil }
        let bytes = Array(lowered.utf8)
        guard bytes.count >= 2, bytes.count.isMultiple(of: 2) else { return nil }
        var out = ""
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let pair = String(decoding: bytes[i..<(i + 2)], as: UTF8.self)
            guard let mapped = table[pair] else { return nil }
            out.append(mapped)
            i += 2
        }
        return out
    }
}
