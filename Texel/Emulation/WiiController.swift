import Foundation

/// Which Wii controller the game is played with. Dolphin is told through the device id it is plugged in as,
/// and the on-screen pad changes to match.
enum WiiController: String, Codable, CaseIterable, Identifiable {
    /// Remote and Nunchuk: most 3D games (Super Mario Galaxy, Twilight Princess, Metroid Prime 3).
    case nunchuk
    /// The Remote alone held like an NES pad: 2D games (New Super Mario Bros. Wii, Donkey Kong Country Returns).
    /// Dolphin turns the d-pad a quarter turn itself, so left on the screen is left in the game.
    case sideways
    /// The Classic Controller: games with traditional controls (Xenoblade, Monster Hunter Tri, Smash Bros. Brawl).
    case classic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nunchuk: "Remote + Nunchuk"
        case .sideways: "Sideways Remote"
        case .classic: "Classic Controller"
        }
    }

    /// Dolphin's id for this controller in `retro_set_controller_port_device`: (2 << 8) | 1 sideways, 3 with the
    /// Nunchuk, 4 with the Classic Controller; MotionPlus adds 6 to the upper byte.
    func device(motionPlus: Bool) -> UInt32 {
        let base: UInt32 = switch self {
        case .sideways: 2
        case .nunchuk: 3
        case .classic: 4
        }
        return ((motionPlus ? base + 6 : base) << 8) | 1
    }

    /// The controller a game starts with before the player picks one, from the first three characters of its
    /// six-character disc ID (the same game in every region).
    static func suggested(forGameID gameID: String?) -> WiiController {
        guard let gameID, gameID.count >= 3 else { return .nunchuk }
        let code = String(gameID.prefix(3))
        if sidewaysGames.contains(code) { return .sideways }
        if classicGames.contains(code) { return .classic }
        return .nunchuk
    }

    /// Games played with the Remote held sideways. The Wii database lists controller support but not the grip,
    /// so this list is chosen by hand: New Super Mario Bros. Wii (SMN), Donkey Kong Country Returns (SF8),
    /// Kirby's Return to Dream Land (SUK), Kirby's Epic Yarn (RK5), Super Paper Mario (R8P), Wario Land: Shake It!
    /// (RWL), Metroid: Other M (R3O), Punch-Out!! (R7P), Mario Party 9 (SSQ), Excite Truck (REX), Excitebots (RX3)
    /// and Sonic and the Secret Rings (RSR).
    static let sidewaysGames: Set<String> = ["SMN", "SF8", "SUK", "RK5", "R8P", "RWL", "R3O", "R7P", "SSQ", "REX", "RX3", "RSR"]

    /// The 248 games whose entry in libretro's Wii database (version 2026.11.15) lists the Classic Controller.
    static let classicGames: Set<String> = Set("""
        DMH DQG DSF R25 R2D R2N R2T R2V R2W R35 R3F R3L R3N R3R R46 R48 R4E R4R R4W R69 R6R R76 R77 R7E R7F R7G R7O R7R
        R7X R84 R8E R8I R96 R9F R9K R9Y RB4 RBH RBI RBM RBR RBS RBX RD4 RDB RDG RDN RDS RE4 RE5 REV REZ RF7 RF9 RFE RFR
        RFS RFU RG2 RG4 RGB RGC RGL RH7 RHC RHI RHR RIJ RIL RJM RJP RJR RJY RJZ RKA RKF RKM RKV RL8 RM5 RM6 RMC RMH RML
        RMM RMP RMX RN2 RNC RNE RNG RNI RNW RNX RNY RO4 RO7 ROM ROQ RP5 RPJ RPM RPO RPU RQC RQG RQN RQR RRW RS4 RSB RSF
        RSS RSV RT5 RTO RTP RTW RTY RU6 RUF RUY RVK RX8 RX9 RXA RXM RXS RXZ RY4 RY9 RYO RYV RZN RZS S25 S2M S2P S2Q S2T
        S2W S2Z S3F S3H S3I S3R S3X S4M S59 S5K S5Q S5T S72 S7C SA6 SA8 SAA SAK SAL SAU SAZ SB3 SB5 SBA SBL SC2 SC7 SCM
        SCP SCY SD9 SDJ SDY SEL SEN SEU SEV SEZ SF4 SFW SGA SGB SGI SGK SH3 SHY SI3 SIM SJB SJJ SJK SJW SKH SKM SKN SKR
        SKS SKZ SL3 SLI SLL SLS SM8 SML SMR SMT SN4 SNC SNH SNI SNJ SNM SNP SNR SNS SNV SNX SOJ SOT SP7 SPV SQL SQV SR6
        SR7 SR8 SR9 SRA SRE SRL SRT SRW SS9 STE STG STJ STK STQ SUR SUX SVH SVM SVT SVY SW4 SW6 SX3 SX4
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
