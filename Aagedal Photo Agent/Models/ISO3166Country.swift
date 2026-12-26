import Foundation

/// Canonical ISO 3166-1 country identity used by IPTC Country Code.
///
/// Metadata stores the stable alpha-3 code. Localized names are derived only for presentation,
/// so changing the app or system language never changes the value written to XMP/IIM.
nonisolated struct ISO3166Country: Identifiable, Hashable, Sendable {
    let alpha2: String
    let alpha3: String

    var id: String { alpha3 }

    func localizedName(locale: Locale = .current) -> String {
        locale.localizedString(forRegionCode: alpha2) ?? alpha3
    }

    static let all: [Self] = {
        alpha2Alpha3Pairs.split(whereSeparator: \.isWhitespace).compactMap { pair in
            let components = pair.split(separator: ":", maxSplits: 1)
            guard components.count == 2 else { return nil }
            return Self(alpha2: String(components[0]), alpha3: String(components[1]))
        }
    }()

    static let alpha3Codes = Set(all.map(\.alpha3))

    nonisolated struct LocalizedEntry: Identifiable, Sendable {
        let country: ISO3166Country
        let displayName: String

        var id: String { country.alpha3 }
    }

    private nonisolated final class LocalizedListCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedLocaleID: String?
        private var cachedEntries: [LocalizedEntry] = []

        func entries(for locale: Locale) -> [LocalizedEntry] {
            let identifier = locale.identifier
            if let existing = lock.withLock({ cachedLocaleID == identifier ? cachedEntries : nil }) {
                return existing
            }
            let built = ISO3166Country.all
                .map { LocalizedEntry(country: $0, displayName: $0.localizedName(locale: locale)) }
                .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            lock.withLock {
                cachedLocaleID = identifier
                cachedEntries = built
            }
            return built
        }
    }

    private static let localizedCache = LocalizedListCache()

    /// Pre-sorted localized country entries cached per locale identifier so SwiftUI pickers
    /// never perform thousands of ICU lookups and comparisons on every body evaluation.
    static func sortedLocalizedEntries(locale: Locale = .current) -> [LocalizedEntry] {
        localizedCache.entries(for: locale)
    }

    static func normalizedAlpha3(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return normalized.isEmpty ? nil : normalized
    }

    static func isValidAlpha3(_ value: String) -> Bool {
        alpha3Codes.contains(value)
    }

    // Current ISO 3166-1 assignments. Kosovo's user-assigned XK/XKX code and the withdrawn AN/ANT
    // and CS/SCG entries are deliberately excluded from standards validation.
    private static let alpha2Alpha3Pairs = """
    AD:AND AE:ARE AF:AFG AG:ATG AI:AIA AL:ALB AM:ARM AO:AGO AQ:ATA AR:ARG AS:ASM AT:AUT AU:AUS AW:ABW AX:ALA AZ:AZE
    BA:BIH BB:BRB BD:BGD BE:BEL BF:BFA BG:BGR BH:BHR BI:BDI BJ:BEN BL:BLM BM:BMU BN:BRN BO:BOL BQ:BES BR:BRA BS:BHS BT:BTN BV:BVT BW:BWA BY:BLR BZ:BLZ
    CA:CAN CC:CCK CD:COD CF:CAF CG:COG CH:CHE CI:CIV CK:COK CL:CHL CM:CMR CN:CHN CO:COL CR:CRI CU:CUB CV:CPV CW:CUW CX:CXR CY:CYP CZ:CZE
    DE:DEU DJ:DJI DK:DNK DM:DMA DO:DOM DZ:DZA EC:ECU EE:EST EG:EGY EH:ESH ER:ERI ES:ESP ET:ETH FI:FIN FJ:FJI FK:FLK FM:FSM FO:FRO FR:FRA
    GA:GAB GB:GBR GD:GRD GE:GEO GF:GUF GG:GGY GH:GHA GI:GIB GL:GRL GM:GMB GN:GIN GP:GLP GQ:GNQ GR:GRC GS:SGS GT:GTM GU:GUM GW:GNB GY:GUY
    HK:HKG HM:HMD HN:HND HR:HRV HT:HTI HU:HUN ID:IDN IE:IRL IL:ISR IM:IMN IN:IND IO:IOT IQ:IRQ IR:IRN IS:ISL IT:ITA JE:JEY JM:JAM JO:JOR JP:JPN
    KE:KEN KG:KGZ KH:KHM KI:KIR KM:COM KN:KNA KP:PRK KR:KOR KW:KWT KY:CYM KZ:KAZ LA:LAO LB:LBN LC:LCA LI:LIE LK:LKA LR:LBR LS:LSO LT:LTU LU:LUX LV:LVA LY:LBY
    MA:MAR MC:MCO MD:MDA ME:MNE MF:MAF MG:MDG MH:MHL MK:MKD ML:MLI MM:MMR MN:MNG MO:MAC MP:MNP MQ:MTQ MR:MRT MS:MSR MT:MLT MU:MUS MV:MDV MW:MWI MX:MEX MY:MYS MZ:MOZ
    NA:NAM NC:NCL NE:NER NF:NFK NG:NGA NI:NIC NL:NLD NO:NOR NP:NPL NR:NRU NU:NIU NZ:NZL OM:OMN PA:PAN PE:PER PF:PYF PG:PNG PH:PHL PK:PAK PL:POL PM:SPM PN:PCN PR:PRI PS:PSE PT:PRT PW:PLW PY:PRY
    QA:QAT RE:REU RO:ROU RS:SRB RU:RUS RW:RWA SA:SAU SB:SLB SC:SYC SD:SDN SE:SWE SG:SGP SH:SHN SI:SVN SJ:SJM SK:SVK SL:SLE SM:SMR SN:SEN SO:SOM SR:SUR SS:SSD ST:STP SV:SLV SX:SXM SY:SYR SZ:SWZ
    TC:TCA TD:TCD TF:ATF TG:TGO TH:THA TJ:TJK TK:TKL TL:TLS TM:TKM TN:TUN TO:TON TR:TUR TT:TTO TV:TUV TW:TWN TZ:TZA UA:UKR UG:UGA UM:UMI US:USA UY:URY UZ:UZB
    VA:VAT VC:VCT VE:VEN VG:VGB VI:VIR VN:VNM VU:VUT WF:WLF WS:WSM YE:YEM YT:MYT ZA:ZAF ZM:ZMB ZW:ZWE
    """
}
