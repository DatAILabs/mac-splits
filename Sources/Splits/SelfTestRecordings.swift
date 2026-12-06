import CoreGraphics
import Foundation

/// Desktop readings Splits recorded on a real day of docking and undocking, for replaying in the self-test.
extension SelfTest {
    /// Baselines #86 to #123 of 25 November 2026 (times moved by a fixed offset; the gaps between readings are as recorded):
    /// four unplugs and four replugs between one laptop (L) and two external displays (E1, E2). Desktop names are replaced
    /// (Writing, Project Plan and Research are the user's three work desktops), and desktops are keyed by the last four
    /// characters of their keys: macOS gives a first desktop it restores at a replug its old key and a new number. Windows on
    /// no desktop or on several are left out.
    ///
    /// One reading per line: `<baseline> <kind> <taken at> | <display>[*]:<width> <desktop>...` per display, `*` marking the
    /// built-in one; a desktop is `k<key>#<number>[!]["<name>"]=<window>,...`, `!` marking a full-screen space.
    /// Splits added k632E and kA7B6 at the unplug between #89 and #90, and k351A and k9446 at the one between #119 and #120,
    /// to stand in for the first desktops of the external displays; kDABC and k0B83 are copies the user made by hand.
    static let plugDay = """
    apps 131=Safari 133=Safari 147=Safari 1163=Safari 1164=Safari 1252=Safari 1341=Safari 1501=Ghostty 1587=Ghostty 2214=Ghostty 2642=Teams 8767=Word 12246=Safari 12826=Ghostty 17919=Safari 17921=Safari 41972=Outlook 48293=Ghostty 61478=Safari 67891=Slack 88793=Outlook 89183=Chrome 89250=Chrome 89403=Chrome 89455=Chrome 89516=Chrome 90753=Transcribe 94283=Chrome 99358=Transcribe 100222=Transcribe 101251=Word 103056=MacParakeet 103272=Teams 104698=Teams 104875=Finder 105677=Safari 105680=Safari 106396=Chrome 106449=Chrome 106518=Finder 106544=Amphetamine 106564=Settings 106922=Outlook
    86 pre-change 2026-11-24T12:47:04Z | L*:1728 k07A4#9"Social"=2642,8767,41972,67891,88793 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 kDABC#754"Project Plan"=131,1587,17919,17921,89403 kEC3B#636"Research"=133,1252,1501,12246,89183,89455 k0B83#755"Writing"=147,1164,12826,61478,89250 k581E#1001=90753
    87 post-change 2026-11-24T12:55:40Z | L*:1728 k07A4#9"Social"=131,133,1164,1252,2642,8767,12246,17919,41972,67891,88793,89455 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 kDABC#754"Project Plan"=89403 k0B83#755"Writing"=89250 k581E#1001=90753 | E1:1920 kAA62#1010"Project Plan"=1587 kEC3B#636"Research"=147,1501,89183 | E2:1920 kC0C3#1013"Writing"=12826,17921,61478
    88 steady 2026-11-24T14:10:03Z | L*:1728 k07A4#9"Social"=2642,8767,41972,67891,88793 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 | E1:1920 kAA62#1010"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1341,1501,89183,89455 k5A90#1029= | E2:1920 kC0C3#1013"Writing"=147,1164,12826,61478,89403,89516
    89 pre-change 2026-11-24T14:50:19Z | L*:1728 k07A4#9"Social"=2642,8767,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753,99358 | E1:1920 kAA62#1010"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183,89455 k5A90#1029= | E2:1920 kC0C3#1013"Writing"=147,1164,12826,61478,89403,89516
    90 post-change 2026-11-24T14:51:04Z | L*:1728 k07A4#9"Social"=131,147,1163,1164,1587,2642,8767,12826,17919,41972,61478,67891,89403,94283 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753,99358 kEC3B#636"Research"=1252,1501,89183,89455 k5A90#1029=
    91 steady 2026-11-24T16:03:34Z | L*:1728 k07A4#9"Social"=1163,1164,2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 kEC3B#636"Research"=1252,1501,89183,89455 k632E#1043"Project Plan"=131,1587,17919,94283 kA7B6#1062"Writing"=147,12826,61478,89403,89516 k581E#1001"Transcribe"=90753,99358,100222
    92 pre-change 2026-11-24T16:12:19Z | L*:1728 k07A4#9"Social"=1163,1164,2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 kEC3B#636"Research"=1252,1501,89183,89455 k632E#1043"Project Plan"=131,1587,17919,94283 kA7B6#1062"Writing"=147,12826,61478,89403,89516 k581E#1001"Transcribe"=90753,99358,100222
    93 post-change 2026-11-24T16:13:14Z | L*:1728 k07A4#9"Social"=2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1101"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183,89455 | E2:1920 kC0C3#1098"Writing"=1164,12826,61478,89403
    94 steady 2026-11-24T16:14:41Z | L*:1728 k07A4#9"Social"=2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1101"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183,89455 | E2:1920 kC0C3#1098"Writing"=1164,12826,61478,89403
    95 steady 2026-11-24T16:49:41Z | L*:1728 k07A4#9"Social"=2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1101"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1341,1501,89183,89455 | E2:1920 kC0C3#1098"Writing"=1164,12826,61478,89403
    96 steady 2026-11-24T18:07:41Z | L*:1728 k07A4#9"Social"=2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1101"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183,89455 | E2:1920 kC0C3#1098"Writing"=1164,12826,61478,89403
    97 pre-change 2026-11-24T18:17:41Z | L*:1728 k07A4#9"Social"=2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1101"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183,89455 | E2:1920 kC0C3#1098"Writing"=1164,12826,61478,89403
    98 post-change 2026-11-24T18:18:47Z | L*:1728 k07A4#9"Social"=131,1163,1164,1587,2642,12826,17919,41972,61478,67891,89403,94283,103056 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 kEC3B#636"Research"=1252,1501,89183,89455
    99 pre-change 2026-11-24T18:18:47Z | L*:1728 k07A4#9"Social"=131,1163,1164,1587,2642,12826,17919,41972,61478,67891,89403,94283,103056 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 kEC3B#636"Research"=1252,1501,89183,89455
    100 post-change 2026-11-24T18:18:54Z | L*:1728 k07A4#9"Social"=131,1163,1164,1587,2642,12826,17919,41972,61478,67891,89403,94283,103056 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 kEC3B#636"Research"=1252,1501,89183,89455
    101 steady 2026-11-24T18:19:45Z | L*:1728 k07A4#9"Social"=131,1163,1164,1587,2642,12826,17919,41972,61478,67891,89403,94283 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 kEC3B#636"Research"=1252,1501,89183,89455
    102 pre-change 2026-11-24T18:25:41Z | L*:1728 k07A4#9"Social"=131,1163,1164,1587,2642,12826,17919,41972,61478,67891,89403,94283 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 kEC3B#636"Research"=1252,1501,89183,89455
    103 post-change 2026-11-24T18:25:55Z | L*:1728 k07A4#9"Social"=131,1252,2642,17919,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1117"Project Plan"=1587,94283 kEC3B#636"Research"=1163,1501,89183,89455 | E2:1920 kC0C3#1120"Writing"=1164,12826,61478,89403
    104 steady 2026-11-24T18:30:41Z | L*:1728 k07A4#9"Social"=131,1252,2642,17919,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1117"Project Plan"=1587,94283 kEC3B#636"Research"=1163,1501,89183,89455 | E2:1920 kC0C3#1120"Writing"=1164,12826,61478,89403
    105 steady 2026-11-24T18:51:41Z | L*:1728 k07A4#9"Social"=131,2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1117"Project Plan"=1587,17919,94283 kEC3B#636"Research"=1163,1252,1501,89183,89455 | E2:1920 kC0C3#1120"Writing"=1164,12826,61478,89403
    106 pre-change 2026-11-24T18:51:41Z | L*:1728 k07A4#9"Social"=131,2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 | E1:1920 kAA62#1117"Project Plan"=1587,17919,94283 kEC3B#636"Research"=1163,1252,1501,89183,89455 | E2:1920 kC0C3#1120"Writing"=1164,12826,61478,89403
    107 post-change 2026-11-24T18:52:12Z | L*:1728 k07A4#9"Social"=131,1164,1587,2642,12826,17919,41972,61478,67891,89403,94283 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"= k581E#1001"Transcribe"=147,90753,99358,100222 kEC3B#636"Research"=1163,1252,1501,89183,89455
    108 steady 2026-11-24T19:02:38Z | L*:1728 k07A4#9"Social"=131,1164,2642,41972,67891,89403,94283 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"=1587,17919 kA7B6#1062"Writing"=12826,61478 k581E#1001"Transcribe"=147,90753,99358,100222 kEC3B#636"Research"=1163,1252,1501,89183,89455
    109 steady 2026-11-24T19:12:41Z | L*:1728 k07A4#9"Social"=131,1164,2642,41972,67891,89403 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"=1587,17919,94283 kEC3B#636"Research"=1163,1252,1501,89183,89455 kA7B6#1062"Writing"=147,12826,61478 k581E#1001"Transcribe"=90753,99358,100222
    110 steady 2026-11-24T19:23:41Z | L*:1728 k07A4#9"Social"=131,1164,2642,41972,67891,89403,103272 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"=1587,17919,94283 kEC3B#636"Research"=1163,1252,1501,89183,89455 kA7B6#1062"Writing"=147,12826,61478 k581E#1001"Transcribe"=90753,99358,100222
    111 steady 2026-11-24T19:45:41Z | L*:1728 k07A4#9"Social"=131,1164,2642,41972,67891,89403,104875 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"=1587,17919,94283 kEC3B#636"Research"=1163,1252,1501,89183,89455 kA7B6#1062"Writing"=147,12826,61478 k581E#1001"Transcribe"=90753,99358,100222
    112 steady 2026-11-24T19:56:41Z | L*:1728 k07A4#9"Social"=131,1164,2642,41972,67891,89403,101251,104698,104875 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"=1587,17919,94283 kEC3B#636"Research"=1163,1252,1501,89183,89455 kA7B6#1062"Writing"=147,12826,61478 k581E#1001"Transcribe"=90753,99358,100222
    113 steady 2026-11-24T20:12:51Z | L*:1728 k07A4#9"Social"=131,1164,2642,41972,67891,89403,101251 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"=1587,17919,94283 kEC3B#636"Research"=1163,1252,1501,89183,89455 kA7B6#1062"Writing"=147,12826,61478 k581E#1001"Transcribe"=90753,99358,100222
    114 pre-change 2026-11-24T20:12:51Z | L*:1728 k07A4#9"Social"=131,1164,2642,41972,67891,89403,101251 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"=1587,17919,94283 kEC3B#636"Research"=1163,1252,1501,89183,89455 kA7B6#1062"Writing"=147,12826,61478 k581E#1001"Transcribe"=90753,99358,100222
    115 post-change 2026-11-24T20:13:01Z | L*:1728 k07A4#9"Social"=131,2642,41972,67891,101251 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"=147 k581E#1001"Transcribe"=1252,1501,1587,17919,89183,90753,94283,99358,100222 | E1:1920 kAA62#1170"Project Plan"=1163,89455 kEC3B#636"Research"= | E2:1920 kC0C3#1173"Writing"=1164,12826,61478,89403
    116 steady 2026-11-24T20:23:51Z | L*:1728 k07A4#9"Social"=131,2642,41972,67891,101251 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"=147 k581E#1001"Transcribe"=1252,1501,1587,17919,89183,90753,94283,99358,100222 | E1:1920 kAA62#1170"Project Plan"=1163,89455 kEC3B#636"Research"= | E2:1920 kC0C3#1173"Writing"=1164,12826,61478,89403
    117 steady 2026-11-24T20:33:51Z | L*:1728 k07A4#9"Social"=131,2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k632E#1043"Project Plan"= kA7B6#1062"Writing"=147 k581E#1001"Transcribe"=1252,1501,1587,17919,89183,94283 | E1:1920 kAA62#1170"Project Plan"=1163,89455 kEC3B#636"Research"= | E2:1920 kC0C3#1173"Writing"=1164,12826,61478,89403,89516,105677,105680
    118 steady 2026-11-24T20:44:03Z | L*:1728 k07A4#9"Social"=2642,41972,67891 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 | E1:1920 kAA62#1170"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 | E2:1920 kC0C3#1173"Writing"=147,1164,12826,61478,89403,89516 k9B59#1186=106396,106449
    119 pre-change 2026-11-24T20:50:51Z | L*:1728 k07A4#9"Social"=2642,41972,67891,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 | E1:1920 kAA62#1170"Project Plan"=131,1163,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 | E2:1920 kC0C3#1173"Writing"=147,1164,12826,61478,89403,89516,106564 k9B59#1186=106396,106449,106518
    120 post-change 2026-11-24T20:53:05Z | L*:1728 k07A4#9"Social"=131,147,1163,1164,1587,2642,12826,17919,41972,61478,67891,89403,89516,94283,106544,106564 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186=106396,106449,106518 kEC3B#636"Research"=1252,1501,89183
    121 steady 2026-11-24T21:09:53Z | L*:1728 k07A4#9"Social"=131,1163,1164,2642,41972,67891,89403,89516,94283,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186=106396,106449,106518 kEC3B#636"Research"=1252,1501,89183 k351A#1193"Project Plan"=1587,17919 k9446#1201"Writing"=147,12826,61478,106564
    122 steady 2026-11-24T21:20:05Z | L*:1728 k07A4#9"Social"=1163,1164,2642,41972,67891,89516,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214,106922 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,12826,61478,89403
    123 steady 2026-11-24T21:30:26Z | L*:1728 k07A4#9"Social"=1163,1164,2642,41972,67891,89516,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,12826,61478,89403
    """

    /// The desktops Splits added during `plugDay`.
    static let plugDayStandIns: Set<String> = ["k632E", "kA7B6", "k351A", "k9446"]

    /// Baselines #130 to #139 of 26 November 2026 (times moved as in `plugDay`): the laptop (L) alone, then plugged into one
    /// ultra-wide external display (H1) between #135 and #136. In the form of `plugDay`, with the same names. macOS
    /// brought back H1's own Project Plan desktop (kC2DA, not E1's kAA62) with three of the four windows the laptop's
    /// stand-in held, and Research whole; the Chrome window #94283 stayed on the stand-in. By #139 the user had moved it,
    /// moved the Writing stand-in to H1 whole, and closed the emptied Project Plan stand-in, all by hand.
    static let ultraWideReplug = """
    apps 131=Safari 147=Safari 1164=Safari 1252=Safari 1501=Ghostty 1587=Ghostty 2214=Ghostty 2642=Teams 12826=Ghostty 17919=Safari 41972=Outlook 48293=Ghostty 61478=Safari 67891=Slack 89183=Chrome 89403=Chrome 89516=Chrome 90753=Transcribe 94283=Chrome 106396=Chrome 106518=Finder 106544=Amphetamine 111881=SystemInformation 111895=Antivirus 112683=Teams 113106=Chrome 113139=Chrome 113318=Chrome
    130 steady 2026-11-25T12:23:30Z | L*:1728 k07A4#9"Social"=1164,2642,41972,67891,89516,106544,111881,111895 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,12826,61478,89403
    131 steady 2026-11-25T12:34:30Z | L*:1728 k07A4#9"Social"=1164,2642,41972,67891,89516,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,12826,61478,89403
    132 steady 2026-11-25T12:59:25Z | L*:1728 k07A4#9"Social"=1164,2642,41972,67891,89516,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,12826,61478,89403
    133 steady 2026-11-25T15:10:13Z | L*:1728 k07A4#9"Social"=2642,41972,67891,89516,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,1164,12826,61478,89403
    134 steady 2026-11-25T15:21:30Z | L*:1728 k07A4#9"Social"=2642,41972,67891,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,12826,61478,89403,89516
    135 pre-change 2026-11-25T15:25:30Z | L*:1728 k07A4#9"Social"=2642,41972,67891,106544,112683 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,12826,61478,89403
    136 post-change 2026-11-25T15:25:44Z | L*:1728 k07A4#9"Social"=2642,41972,67891,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=94283 k9446#1201"Writing"=147,12826,61478,89403 | H1:3840 kC2DA#1300"Project Plan"=131,1587,17919 kEC3B#636"Research"=1252,1501,89183
    137 pre-change 2026-11-25T15:25:44Z | L*:1728 k07A4#9"Social"=2642,41972,67891,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=94283 k9446#1201"Writing"=147,12826,61478,89403 | H1:3840 kC2DA#1300"Project Plan"=131,1587,17919 kEC3B#636"Research"=1252,1501,89183
    138 post-change 2026-11-25T15:25:49Z | L*:1728 k07A4#9"Social"=2642,41972,67891,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 k351A#1193"Project Plan"=94283 k9446#1201"Writing"=147,12826,61478,89403 | H1:3840 kC2DA#1300"Project Plan"=131,1587,17919 kEC3B#636"Research"=1252,1501,89183
    139 steady 2026-11-25T15:31:30Z | L*:1728 k07A4#9"Social"=2642,41972,67891,106544 kDA8B#10"Dotfiles"=48293 kCB22#11"Splits"=2214,113106,113139 k581E#1001"Transcribe"=90753 k9B59#1186"Scratchpad"=106396,106518 | H1:3840 kC2DA#1300"Project Plan"=131,1587,17919,94283 kEC3B#636"Research"=1252,1501,89183 k9446#1201"Writing"=147,12826,61478,89403 k4B70#1307!=113318
    """

    /// The desktops Splits added that `ultraWideReplug` holds, both on 25 November.
    static let ultraWideReplugStandIns: Set<String> = ["k351A", "k9446"]

    /// `plugDay`, or another recording in its form, as readings.
    static func readings(_ text: String) -> [WindowHomes.Reading] {
        let lines = text.split(separator: "\n").map(String.init)
        var apps: [CGWindowID: String] = [:]
        for pair in lines.first(where: { $0.hasPrefix("apps ") })?.split(separator: " ").dropFirst() ?? [] {
            let parts = pair.split(separator: "=")
            if parts.count == 2, let id = CGWindowID(parts[0]) { apps[id] = String(parts[1]) }
        }
        let desktopPattern = try! NSRegularExpression(pattern: #"k([0-9A-F]{4})#(\d+)(!?)(?:"([^"]*)")?=([0-9,]*)"#)
        let stamp = ISO8601DateFormatter()
        return lines.filter { !$0.hasPrefix("apps ") }.compactMap { line -> WindowHomes.Reading? in
            let parts = line.components(separatedBy: " | ")
            let head = parts[0].split(separator: " ")
            guard head.count == 3, let id = Int(head[0]), let taken = stamp.date(from: String(head[2])) else { return nil }
            var spaces: [SpaceInfo] = []
            var windows: [DesktopSnapshot.Window] = []
            var widths: [String: CGFloat] = [:]
            var displays: [DesktopSnapshot.Display] = []
            var names: [String: String] = [:]
            for part in parts.dropFirst() {
                let label = part.prefix(while: { $0 != " " })
                let fields = label.split(separator: ":")
                guard fields.count == 2, let width = Double(fields[1]) else { continue }
                let builtIn = fields[0].hasSuffix("*")
                let display = String(fields[0].filter { $0 != "*" })
                widths[display] = CGFloat(width)
                displays.append(DesktopSnapshot.Display(uuid: display, frame: .zero, builtIn: builtIn))
                var number = 0
                for match in desktopPattern.matches(in: part, range: NSRange(part.startIndex..., in: part)) {
                    func group(_ index: Int) -> String? { Range(match.range(at: index), in: part).map { String(part[$0]) } }
                    guard let short = group(1), let space = group(2).flatMap(Int.init) else { continue }
                    let key = "k" + short
                    let fullScreen = group(3) == "!"
                    if !fullScreen { number += 1 }
                    spaces.append(SpaceInfo(display: display, identifier: display, key: key, id: space, number: fullScreen ? 0 : number, isFullscreen: fullScreen))
                    if let name = group(4) { names[key] = name }
                    for window in (group(5) ?? "").split(separator: ",").compactMap({ CGWindowID($0) }) {
                        windows.append(DesktopSnapshot.Window(id: window, pid: 1, app: apps[window] ?? "App", frame: .zero, desktops: [key]))
                    }
                }
            }
            var snapshot = DesktopSnapshot(spaces: spaces, windows: windows, displayWidths: widths)
            snapshot.displays = displays
            snapshot.givenNames = names
            snapshot.takenAt = taken
            return WindowHomes.Reading(id: id, kind: String(head[1]), snapshot: snapshot)
        }
    }
}
