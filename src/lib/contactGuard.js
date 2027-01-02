// Shared contact-bypass guard for public text (listings, comments,
// ratings). Morning deep check 2026-12-17: the three copies had
// drifted and all were walk-around-able (underscore/comma phone
// separators, fullwidth digits, +44/+1 numbers, "richard @ gmail .
// com", "whatsapp richard123", example.xyz). One helper now.
// Client gate only — the DB mirror is milestone-73.sql (draft).
const WORD_DIGITS = { zero: "0", oh: "0", nought: "0", naught: "0", nil: "0", one: "1", two: "2", three: "3", four: "4",
  five: "5", six: "6", seven: "7", eight: "8", nine: "9" };

export function hasContactDetails(text) {
  let v = String(text || "").normalize("NFKD") // NFKD so combining marks split off and strip below
    // Night 2026-12-25: strip ALL format/combining marks (zero-width,
    // soft hyphen, word joiner, combining accents inside platform
    // names) and fold Greek/IPA lookalikes + negative-circled digits.
    .replace(/[\u00ad\u061c\u180e\u200b-\u200f\u202a-\u202e\u2060-\u2064\u2066-\u206f\ufeff]/g, "")
    .replace(/\p{M}/gu, "")
    .replace(/[αɑа]/g, "a").replace(/[εе]/g, "e").replace(/[ιі]/g, "i")
    .replace(/[οо]/g, "o").replace(/[ρр]/g, "p").replace(/[τт]/g, "t")
    .replace(/[χх]/g, "x").replace(/[ᴡ]/g, "w").replace(/[ɢ]/g, "g")
    .replace(/[⓿❶-❾➊-➒]/g, (c) => "0123456789123456789"["⓿❶❷❸❹❺❻❼❽❾➊➋➌➍➎➏➐➑➒".indexOf(c)])
    .replace(/。/g, ".")
    .replace(/[٠-٩۰-۹०-९০-৯]/g, (c) => String(c.charCodeAt(0) % 0x10)); // Arabic-Indic/Persian/Devanagari/Bengali digits
  // Asking to stay in-app is honest, not a bypass.
  v = v.replace(/\b(chat|message|dm|reach) me (on|in|here on) (pulsemarket|this app|the app|here)\b/gi, " ");
  v = v.replace(/\bdm me here\b/gi, " ");
  // 2026-12-29 night: staying in-app is honest ("add me here",
  // "find me here on pulsemarket"); size on the profile is too.
  v = v.replace(/\b(add|find) me here( on pulsemarket)?\b/gi, " ");
  v = v.replace(/\b(see|check) (my )?profile for (size|sizes|measurements)\b/gi, " ");
  // Night 2026-12-30 honest phrases were blocked: item details in
  // the photo/description, price chat kept here, a picture frame,
  // and a place name after a bank word ("kuda richard area").
  v = v.replace(/\bsee (the )?photo for details\b/gi, " ");
  v = v.replace(/\bdetails in (the )?photo description\b/gi, " ");
  v = v.replace(/\bdm me for (the )?price here\b/gi, " ");
  v = v.replace(/\blink in (my |the )?profile picture frame\b/gi, " ");
  v = v.replace(/\b(ig|instagram|tiktok)\s*:\s*(instagram|tiktok)\s+(themed|style)\b/gi, " "); // "ig: instagram themed top"
  v = v.replace(/\b(ig|instagram|telegram|tiktok|whatsapp)[- ](worthy|themed|style)\b/gi, " ");
  // 2026-12-20 honest phrases: follow-me-here, product words.
  v = v.replace(/\bfollow me (for more|here|on pulsemarket)\b/gi, " "); // 2026-12-23: no trailing swallow (hid @handles)
  v = v.replace(/\b(snap button|facebook marketplace|handle is broken|handle broken|bag handle|leather handle|handle leather|handle strong|strong handle|handle and strap|handle with care|handle is leather)\b/gi, " "); // 2026-12-24
  v = v.replace(/\bhandle\s*:\s*(leather|strong|wooden|metal|plastic)\b/gi, " ");
  v = v.replace(/\b(username (print|printed)|my username is printed)\b/gi, " ");
  v = v.replace(/\b(chat|message) me outside (school|lecture|class|work) hours( here| in this app)?\b/gi, " ");
  v = v.replace(/\baccount number of pages\b/gi, " "); // 2026-12-25: no trailing swallow (ate a phone)
  v = v.replace(/\b(talk|chat|meet) outside (the )?(lecture|school|class|work)( hall| hours)?\b/gi, " ");
  v = v.replace(/\b(check|see|view) (my )?bio for (size|measurements|sizes)\b/gi, " ");
  v = v.replace(/\blink in (the )?bio of (the )?manufacturer\b/gi, " ");
  v = v.replace(/\b(wa|tg|tt|ig|snap|imo|x)\s*:\s*(waist|button|large|state|thank god)\b/gi, " ");
  v = v.replace(/\bimo state\b/gi, " "); // Imo State is a place, not the app
  v = v.replace(/\b(from|based in|in) imo\b/gi, " "); // 2026-12-31: "from imo, based in ph" is a place
  v = v.replace(/\bsnap chat (dress|shirt|shoes|bag|cap|hoodie|book|top|skirt|gown|sneakers)\b/gi, " ");
  // Deep check 2026-12-21 honest product phrases (were blocked):
  v = v.replace(/\b(twitter (bird|logo)|telegram app|discord server|instagram (dress|shirt|shoes|bag|cap|hoodie|book)|tiktok (dress|shirt|shoes|bag|cap|hoodie|book|leggings))\b/gi, " ");
  // 2026-12-19: Cyrillic lookalikes ("whаtsapp richard") folded.
  v = v.replace(/[аеоірсхуАЕОІРСХУ]/g, (c) => "aeoipcxyAEOIPCXY"["аеоірсхуАЕОІРСХУ".indexOf(c)]);
  const lower = v.toLowerCase();
  if (/(https?:\/\/|www\.|\bwa\.me\b|\bt\.me\/)/i.test(v)) return true;
  // Email, plain and obfuscated: a@b.com, a @ b . com, a[at]b(dot)com,
  // a at b dot com.
  if (/[\w.+-]+\s*(?:@|\[at\]|\(at\))\s*[\w-]+\s*(?:\.|\(dot\)|\[dot\])\s*[a-z0-9]{2,}/i.test(v)) return true;
  if (/\b[\w.+-]+\s+at\s+[\w-]+\s+dot\s+c\s*o\s*m\b/i.test(v)) return true;
  if (/\b[\w.+-]+\s+at\s+[\w-]+\s+dot\s+(com|net|org|ng|io|co|me)\b/i.test(v)) return true;
  if (/\b[\w.+-]+[\s@]+(gmail|yahoo|outlook|hotmail)\s+dot\s+(com|net|org)\b/i.test(v)) return true;
  if (/\b(gmail|yahoo|outlook|hotmail)\s*\.\s*c\s*0\s*m\b/i.test(v)) return true; // gmail.c0m
  if (/\b(gmail|yahoo|outlook|hotmail)\s+dot\s+c\s*o\s*m\b/i.test(v)) return true;
  if (/\b[\w.+-]{3,}\s+(gmail|yahoo|outlook|hotmail)\s+(com|net|org)\b/i.test(v)) return true; // richard gmail com
  // Domains: known TLDs with no space after the dot (so "Price is
  // firm. Me I no go reduce" passes), spaced-dot only for long TLDs,
  // and any domain carrying a path (linktr.ee/richard, x.xyz/abc).
  if (/\b[\w-]+\.(com|net|org|ng|io|co|me|ly|xyz|shop|store|site|online|app|dev|ai|ee|link|page|bio|social|chat|info|biz)\b/i.test(v)) return true;
  if (/\b[\w-]+\s*\.\s*(com|net|org|ng)\b/i.test(v)) return true;
  if (/\b[\w-]+\.[a-z]{2,}\/\S+/i.test(v)) return true;
  // Night deep check 2026-12-21: spaced/misspelled platforms, Signal/
  // IMO, bio pointers, brace-obfuscated email, bank details in public.
  const squashed = lower.replace(/\b(w\s*h\s*a\s*t\s*s\s*a\s*p\s*p|w\s*a\s*t\s*s\s*a\s*p\s*p|t\s*e\s*l\s*e\s*g\s*r\s*a\s*m)\b/g,
    (m) => m.replace(/\s+/g, ""));
  if (/\b(whatsapp|telegram|whatsappp|watsapp|wh4tsapp|whatsap|tele\s*gram|signal|imo)\s*[:@-]\s*@?[\w.]{2,}/i.test(squashed)) return true;
  if (/\b(whatsapp|telegram|whatsappp|watsapp|wh4tsapp|signal|imo)\s+(me\s+)?@?[\w.]*\d[\w.]*/i.test(squashed)) return true;
  if (/\b(signal|imo) me\b/i.test(squashed)) return true;
  if (/\b[\w.]{3,}\s+on\s+(signal|imo)\b/i.test(squashed)) return true;
  if (/\b(tele\s+gram|whats\s+app|insta\s+gram|tik\s+tok)\s+@?[\w.]{2,}/i.test(lower)) return true; // 2026-12-23 spaced platforms
  if (/\b(i\s+g|w\s+a|t\s+g)\s+@?[\w.]*\d[\w.]*/i.test(lower)) return true;
  if (/\bsee\s+(my\s+)?bio\b/i.test(lower)) return true;
  if (/\b(number|phone|contact|details)\s+(is\s+)?in\s+(my\s+)?(bio|profile)\b/i.test(lower)) return true;
  if (/\bcheck\s+(my\s+)?(bio|profile)\s+for\s+(my\s+)?(number|phone|contact)\b/i.test(lower)) return true;
  if (/\b(move|continue|meet|talk|chat)\s+(to|on|outside)\s+(whatsapp|telegram|instagram|the app|this app|app)\b/i.test(lower)
      && !/\b(move|continue|meet|talk|chat)\s+(to|on)\s+(pulsemarket|this app|the app)\b/i.test(lower)) return true;
  if (/[\w.+-]+\s*\{at\}\s*[\w-]+\s*\{dot\}\s*[a-z]{2,}/i.test(v)) return true;
  if (/\b(account number|bank transfer|pay (to|into) my account|transfer to my account)\b[^.]{0,25}\d[\d\s-]{7,}\d/i.test(lower)) return true;
  // Morning deep check 2026-12-22: bank details / email / bio
  // pointers that walked past ("bank: 0123456789", "link in bio",
  // "richard @ gmail com", "@ richardopene", "richard(dot)com").
  if (/\b(bank|acct|account|transfer to|pay into)\b[^.]{0,20}\d[\d\s-]{8,}\d/i.test(lower)) return true;
  if (/\b\d[\d\s-]{8,}\d\s+(first ?bank|gtbank|gtb|gt|access( bank)?|union( bank)?|opay|palmpay|moniepoint|uba|zenith|kuda)\b/i.test(lower)) return true; // 2026-12-29: bare access/firstbank/gt/union leaked
  if (/[\w.+-]+\s*@\s*(gmail|yahoo|outlook|hotmail)\s+(com|net|org)\b/i.test(v)) return true;
  if (/\b[\w.+-]+\s+at\s+(gmail|yahoo|outlook|hotmail)\b/i.test(v)) return true;
  if (/\b(my\s+)?(e-?mail|mail)\s+(is\s+)?[\w.+-]+\s+(gmail|yahoo|outlook|hotmail)\b/i.test(v)) return true;
  if (/\b(link|links)\s+in\s+(my\s+)?bio\b/i.test(lower)) return true;
  if (/\bcheck\s+(my\s+)?bio\b/i.test(lower)) return true;
  if (/@\s+[\w.]{3,}/.test(v)) return true;
  if (/[\w-]+\s*(\(dot\)|\[dot\])\s*(com|net|org|ng)\b/i.test(v)) return true;
  // Phone: fold spelled digits, collapse any separator between digit
  // groups, then Nigerian + international (+country) shapes.
  const spelled = lower.replace(/(zero|oh|nought|naught|nil|one|two|three|four|five|six|seven|eight|nine)(?=\d)/g,
    (w) => WORD_DIGITS[w]).replace(/(\d)(zero|oh|nought|naught|nil|one|two|three|four|five|six|seven|eight|nine)\b/g,
    (m, d, w) => d + WORD_DIGITS[w])
    .replace(/\b(zero|oh|nought|naught|nil|one|two|three|four|five|six|seven|eight|nine)\b/g,
    (w) => WORD_DIGITS[w])
    .replace(/(\d)\s*[li]\s*(\d)/g, "$11$2").replace(/(\d)\s*[li]\s*(\d)/g, "$11$2"); // 0803 l23…
  // No regex lookbehind (old Safari <16.4 blanks the whole app).
  // Night deep check 2026-12-20: a letter split inside the number
  // ("0803a1234567") walked past — collapse digit-letter-digit too.
  const joined = spelled.replace(/(\d)\s*(?:and|then|plus|x)\s*(?=\d)/g, "$1")
    .replace(/(\d)\s*(?:and|then|plus|x)\s*(?=\d)/g, "$1"); // 2026-12-25: "0803 and 123 and 4567"
  const digits = joined.replace(/(\d)o(?=\d)/g, "$10").replace(/(\d)[a-z](?=\d)/g, "$1").replace(/(\d)[a-z](?=\d)/g, "$1")
    .replace(/(\d)[^\da-z]+(?=\d)/g, "$1") // "+" between digit groups too ("0803+123+4567"); a leading +234 has no digit before it, so it survives.replace(/(\d)[xX](?=\d)/g, "$1")
    .replace(/\bo(?=[789][01]\d{8}\b)/g, "0");
  if (/(\+?234|0)[789][01]\d{8}/.test(digits)) return true;
  if (/(^|\D)[789][01]\d{8}(\D|$)/.test(digits)) return true; // bare 10-digit, no leading 0
  if (/(\+|00)\d{8,15}\b/.test(digits)) return true;
  // Social handles: "whatsapp: x", "IG: x", "whatsapp richard123",
  // "my whatsapp is richard123", "dm me on whatsapp". Product words
  // pass: "WhatsApp phone case", "Instagram ring light" (no digit,
  // no connector).
  if (/\b(whatsapp|whats app|whats-app|watsapp|telegram|instagram|insta|snapchat|snap|tiktok|ig|wa|tg|tt)\s*[:@-]\s*@?[\w.]{2,}/i.test(v)
      && !/\b(ig|instagram|tiktok)\s*:\s*(instagram|tiktok)\s+(themed|style)\b/i.test(v)) return true;
  if (/\b(whatsapp|whats app|telegram|instagram|insta|snapchat|tiktok)\s+(is\s+)?@?[\w.]*\d[\w.]*/i.test(v)) return true;
  // Handle with no digit/colon ("my ig is richardopene") — product
  // words after the platform name pass ("instagram ring light").
  for (const handle of v.matchAll(/\b(?:my\s+)?(ig|instagram|insta|telegram|tiktok|snapchat|snap|whatsapp|whats app|tg|tt|wa|facebook|fb|twitter|discord)\s+(?:is\s+)?@?([\w.]{3,})/gi)) {
    if (!/^(phone|case|cover|ring|light|themed|instagram|tiktok|style|worthy|dress|shirt|shoes|bag|watch|filter|print|green|blue|photo|picture|video|song|music|dance|trend|challenge|account|page|shop|seller|buyer|only|please|me|us|here|bird|logo|app|tutorial|server|hoodie|cap|book|leggings|top|skirt|gown|sneakers|hoodie|trouser|trousers|jacket)$/i.test(handle[2])) return true;
  }
  if (/\bsnap me\s+@?[\w.]{3,}/i.test(v)) return true;
  if (/@[\w.]{3,}\s+on the gram\b/i.test(v)) return true;
  if (/\b(dm|message|chat|reach|contact|ping|text|call|add)( me)?( here)? on (whatsapp|whats app|whats-app|telegram|instagram|insta|snapchat|snap|tiktok|signal|imo)\b/i.test(v)) return true;
  if (/\b(whats-?app|whats app) me\b/i.test(v)) return true;
  if (/\b[\w.]{3,}\s+on the gram\b/i.test(v)) return true;
  if (/\bmy (e-?mail|mail) is\s+[\w.+-]+\s+(at|@)\s*(gmail|yahoo|outlook|hotmail)\b/i.test(v)) return true;
  if (/\b(message|chat|dm|reach|contact) me outside\b/i.test(v)) return true;
  if (/\b(whatsapp me|dm me|message me on|chat me on)\b/i.test(v)) return true;
  // 2026-12-19 night: handle-before-platform / spoken forms.
  if (/@[\w.]{3,}\s+(on\s+)?(instagram|ig|tiktok|telegram|twitter|facebook|discord|snapchat|the gram)\b/i.test(v)) return true;
  if (/\b[\w.]{3,}\s+on\s+(instagram|ig|tiktok|telegram|twitter|facebook|discord|snapchat)\b/i.test(v) && !/\b(ring light|phone case|themed|style)\b/i.test(v)) return true;
  if (/\b(find|follow|add|search) me\s+@?[\w.]{3,}/i.test(v)) return true;
  if (/\b(my\s+)?(handle|username|user name)\s*[:@-]?\s*(is\s+)?@?[\w.]{3,}/i.test(v)) return true;
  if ((v.match(/@[\w.]{4,}/g) || []).some((h) => h.toLowerCase() !== "@pulsemarket")) return true; // bare @handle; 2026-12-29: adding @pulsemarket used to shield a second handle
  if (/\b(discord|facebook|twitter|x|fb)\s*[:@]\s*@?[\w.]{2,}/i.test(v)) return true;
  if (/\b(x|twitter|discord|facebook)\s+handle\s+@?[\w.]{2,}/i.test(v)) return true;
  if (/\b[\w-]+\s+dot\s+(com|net|org|ng|io|co|me|ly|ee|xyz|shop|store|online|app)\b/i.test(v)) return true; // 2026-12-30: 'richard dot shop' passed
  if (/\bwww\s+[\w-]+\s+(com|net|org|ng)\b/i.test(v)) return true;
  // 2026-12-30: solicitation without the detail itself passed.
  if (/\b(ask|dm|message|text|call)\s+(me\s+)?for\s+(my\s+)?(number|phone|bank details|account details|account number)\b/i.test(v)) return true;
  if (/\b(let'?s|lets|talk|chat|message|text|call|reach me|contact me)\b[^.]{0,20}\boutside\b/i.test(v)) return true;
  if (/\b(phone number|number|contact|handle)\s+(is\s+)?in my (profile|bio)\b/i.test(v)) return true;
  // Night 2026-12-23 bypasses: "my x is richard123", bare linktree,
  // "see profile for number". Product words still pass.
  if (/\bmy x is\s+@?(?!(xs|s|m|l|xl|xxl|xxxl|small|medium|large)\b)[\w.]{3,}/i.test(v)) return true; // size text passes
  if (/\b(linktree|linktr|beacons)\b/i.test(v)) return true;
  if (/\b(see|check)\s+(my\s+)?(profile|bio)\s+(for|to get)\s+(my\s+)?(number|phone|contact|handle|whatsapp)\b/i.test(v)) return true;
  // 2026-12-24 bypasses: misspelled platform + bare handle, discord
  // server invite (exemption above removed "discord server" only),
  // search/same-name pointers, profile link, fee-avoidance, split phone.
  if (/\b(whatsappp|watsap|watsapp|whatsap|wh4tsapp)\s+@?[\w.]{3,}/i.test(v)) return true;
  if (/\bjoin my (discord|telegram|whatsapp)\b/i.test(v)) return true;
  if (/\b(search|find)\s+[\w.]{3,}\s+on\s+(insta|instagram|ig|tiktok|whatsapp|telegram|facebook|twitter|x|snapchat|discord)\b/i.test(v)) return true;
  if (/\bsame name on (insta|instagram|ig|tiktok|whatsapp|telegram|facebook|twitter|x|snapchat|discord)\b/i.test(v)) return true;
  if (/\b(link|links)\s+in\s+(my\s+)?profile\b/i.test(lower)) return true;
  if (/\bmy bio has it\b/i.test(lower)) return true;
  if (/\b(pay direct|deal direct|direct deal|outside (the )?app|off app)\b[^.]{0,30}\b(save|cheaper|no fee|no fees|less|discount)\b/i.test(lower)) return true;
  if (/\b(no fees?|save (the )?[0-9]+ ?(percent|%|fee))\b[^.]{0,30}\b(direct|outside|off app|transfer)\b/i.test(lower)) return true;
  if (/\btransfer to my (opay|palmpay|moniepoint|kuda|gtb|gtbank|access|uba|zenith|first bank)\b/i.test(lower)) return true;
  if (/\b(number|phone) ends( in| with)?\s*\d{3,}/i.test(lower)) return true;
  // Night 2026-12-24: bank-first details, slang platforms, profile
  // pointers, email fragments. Honest phrases exempted first.
  const honest = lower
    .replace(/\baccount number of pages\b/g, " ")
    .replace(/\b(talk|chat|meet) outside (the )?(lecture|school|class|work)( hall| hours)?\b/g, " ")
    .replace(/\bcheck (my )?bio for (size|measurements|sizes)\b/g, " ")
    .replace(/\blink in (the )?bio of (the )?manufacturer\b/g, " ")
    .replace(/\b(opay|palmpay|moniepoint|kuda) [a-z]+ (area|street|road)\b/g, " "); // 2026-12-30 place, not a handle
  if (/\b(opay|palmpay|moniepoint|kuda|gtbank|gtb|access bank|uba|zenith|first bank)\b[^.]{0,15}\d[\d\s-]{7,}\d/i.test(honest)) return true;
  if (/\b(pay|send|transfer) to\s+\d[\d\s-]{7,}\d/i.test(honest)) return true;
  if (/\b(send|pay|transfer) to (my )?(opay|palmpay|moniepoint|kuda|gtbank|gtb|access|uba|zenith)\s+(?!(area|junction|gate|road|street|branch|office|pos|agent)\b)[\w.]{3,}/i.test(honest)) return true; // 2026-12-31: "transfer to gtb area" is a place
  if (/\b(transfer|pay) first\b[^.]{0,20}\b(ship|send|deliver|release)\b/i.test(honest)) return true;
  if (/\b(pay|deal|chat|talk|move|continue)\b[^.]{0,15}\boutside( the app| app)?\b[^.]{0,20}\b(cheaper|save|no fee|less|discount)\b/i.test(honest)) return true;
  if (/\bdeal outside( the)? app\b/i.test(honest)) return true;
  if (/\bno (service )?fee\b[^.]{0,20}\b(direct|outside|off app)\b/i.test(honest)) return true;
  if (/\b(zap|tgram|tele)(\s+me\b|\s*[:@]\s*@?[\w.]{3,}|\s+is\s+@?[\w.]{3,}|\s+@?[\w.]*\d[\w.]*)/i.test(honest)) return true;
  if (/\b(whatsapp|watsapp|whatsap)\s+@?(?!(phone|case|cover|themed|style|worthy|app|shirt|shoes|dress|bag|hoodie|top|skirt|trouser|trousers|jacket|sneakers|cap)\b)[\w.]{3,}/i.test(squashed)) return true; // product words pass
  if (/\bmy (zap|tele|tgram) is\s+@?[\w.]{3,}/i.test(honest)) return true;
  if (/\bgreen app\s+@?(?!(themed|style|shirt|dress)\b)[\w.]{3,}/i.test(honest)) return true;
  if (/\b(check|see) (my )?profile\b/i.test(honest)) return true;
  if (/\b(profile|bio) has (my )?(details|number|contact|it)\b/i.test(honest)) return true;
  if (/\blink on (my )?profile\b/i.test(honest)) return true;
  if (/\bsearch my name (everywhere|online|on)\b/i.test(honest)) return true;
  if (/[\w.+-]+\s*(\[at\]|\(at\))\s*(gmail|yahoo|outlook|hotmail)\b/i.test(honest)) return true;
  if (/\b(gmail|yahoo|outlook|hotmail)\s*[:@]?\s*(is\s+)?(?!app\b|account\b|login\b)[\w.]{3,}/i.test(honest)) return true; // 2026-12-26: "gmail: name" / "gmail is name" slipped
  // Night 2026-12-25 bypasses: leet/misspelled platforms, separator
  // variants, bare signal/imo handle, pointers. Product words pass.
  const plat = "(?:wh4ts4pp|what5app|wha7sapp|wassap|wazap|wasap|whatapp|whats[-_./=]app|w\\.h\\.a\\.t\\.s\\.a\\.p\\.p|telegr4m|te1egram|inst4gram|1nstagram|snapch4t|tikt0k|faceb00k|disc0rd)";
  if (new RegExp("\\b" + plat + "\\s*[:@=/.-]?\\s*@?[\\w.]{2,}").test(honest)) return true;
  if (/\b(whatsapp|telegram|instagram|ig|wa|tg)\s*[=/]\s*@?[\w.]{2,}/i.test(honest)) return true;
  if (/\b(i\.g|w\.a|t\.g)(?:\s+|\s*[:@-]\s*)@?[\w.]{2,}/i.test(honest)) return true; // 2026-12-29: "t.g richard123" 
  if (/\b(signal|imo)\s+(is\s+)?@?[\w.]{3,}/i.test(honest) && !/\b(signal|imo)\s+(is\s+)?(weak|strong|lost|app|only|based|state|area|town|boy|girl|man|woman)\b/i.test(honest)) return true;
  if (/\b[\w.]{3,}\s+on\s+(whatsapp|signal|imo)\b/i.test(honest)) return true;
  if (/\bgreen app\s*[:@-]\s*@?[\w.]{2,}/i.test(honest)) return true;
  if (/\b(find|search) me on\b/i.test(honest)) return true;
  if (/\bsame name everywhere\b/i.test(honest)) return true;
  if (/\b(opay|palmpay|moniepoint|kuda)\s+@?[\w.]*\d[\w.]*/i.test(honest)) return true;
  if (/\be-?mail\s+@?[\w.]*\d[\w.]*/i.test(honest)) return true;
  // 2026-12-27 bypasses: handle-before-platform (snap/x/fb), bare
  // x/viber/skype/wechat/kik/zap/tele + handle, whatsappme, search
  // <name> everywhere, blue/camera app + handle. Product words pass
  // ("blue camera bag", "search everywhere for quality", "x large").
  if (/\b[\w.]{3,}\s+on\s+(snap|x|fb)\b/i.test(honest)) return true;
  if (/\bx\s+@?(?!(large|small|medium|xl|xxl|box|ray|series|model|pro|max|ultra|phone|case|cover|themed|style|shirt|dress|bag|shoes|cap|hoodie|book|top|skirt|sneakers|controller|console)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(viber|skype|wechat|kik)\s*(is\s+|[:@-]\s*)?@?(?!(phone|case|cover|app|themed|style|worthy|shirt|dress|bag|shoes|cap|hoodie|book|top|skirt|sneakers|tutorial)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(zap|tele)\s+(is\s+)?@?(?!(lens|photo|stain|cleaner|themed|style|shirt|dress|bag|shoes|cap|hoodie|book|top|skirt|sneakers)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\bwhatsappme\b/i.test(honest)) return true;
  if (/\bsearch\s+(?!everywhere\b|for\b)@?[\w.]{3,}\s+everywhere\b/i.test(honest)) return true;
  if (/\b(blue|camera) app\s*[:@-]?\s*@?(?!(themed|style|tutorial|guide|icon|logo|print|shirt|dress|bag|shoes|cap|hoodie|book|top|skirt|sneakers|filter|photo|picture|video)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  // Night 2026-12-27 bypasses: threads, spaced-letter platforms,
  // ig variants, bank-name + account, off-app lures, name pointers.
  if (/\bthreads\s*(is\s+|[:@-]\s*)?@?(?!(phone|case|cover|app|themed|style|shirt|dress|bag|shoes|cap|hoodie|book|top|skirt|sneakers|tutorial|dress|sewing|tailor|for|and|needle|pack|set|kit|thread)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b[\w.]{3,}\s+on\s+threads\b/i.test(honest)) return true;
  const spaced = honest.replace(/\b(?:[a-z]\s+){2,}[a-z]\b/g, (m) => m.replace(/\s+/g, ""));
  if (/\b(snapchat|snap|discord|instagram|telegram|tiktok|whatsapp|facebook)\s+@?[\w.]{3,}/i.test(spaced)
      && !/\b(snapchat|instagram|tiktok|telegram|discord|whatsapp|facebook)\s+(dress|shirt|shoes|bag|cap|hoodie|book|app|server|themed|style|top|skirt|sneakers|ring|light|phone|case|cover|filter|photo|video|song|music|dance|trend|challenge|account|page|shop|seller|buyer|only|please|me|here|bird|logo|tutorial|leggings|gown)\b/i.test(spaced)) return true;
  if (/\b(i\s+g|i_g|ig\.[a-z])\s*@?[\w.]{2,}/i.test(honest) && !/\big\.(com|ng)\b/i.test(honest)) return true;
  if (/\bwhatsapp_[\w.]{2,}/i.test(honest)) return true;
  if (/\b(face\s+book|tik-tok)\s+@?[\w.]{3,}/i.test(honest)) return true;
  if (/\b[\w.]{3,}\s+on\s+insta\b/i.test(honest)) return true;
  if (/\b(access|firstbank|first bank|gtbank|uba|zenith|opay|palmpay|moniepoint|kuda)\s*[:]?\s*\d[\d\s-]{7,}\d/i.test(honest)) return true;
  if (/\bsend (money|payment) to\s+\d[\d\s-]{7,}\d/i.test(honest)) return true;
  if (/\b(opay|palmpay|moniepoint|kuda)\s*:\s*@?[\w.]{3,}/i.test(honest)) return true;
  if (/\b(outside app|off app|continue outside|deal outside)\b/i.test(honest)) return true;
  if (/\b[\w.]{3,}\s+gmail\b/i.test(honest) && !/\bgmail\s+(app|account|login)\b/i.test(honest)) return true;
  if (/\bgreen app me\b/i.test(honest)) return true;
  if (/\bmy name everywhere\b/i.test(honest)) return true;
  if (/\bgoogle\s+@?[\w.]{4,}\b/i.test(honest) && !/\bgoogle\s+(pixel|phone|maps|drive|photos|play|home|nest|watch|buds|tv|chrome|search|account|app|meet|docs|sheets|calendar|translate|assistant)\b/i.test(honest)) return true;
  if (/\b[\w-]+\.(technology|museum|travel|pro|xyz|online|site|store|shop)\b/i.test(honest)) return true;
  if (/[\w-]+\s*(\(dot\)|\[dot\]|\.)\s*(xyz|technology|museum|travel|pro|online|site)\b/i.test(honest)) return true;
  // Morning 2026-12-28 bypasses: handle/photo pointers, direct-pay
  // lure, payment-app handle, app slang. Product words still pass
  // ("chat app tutorial", "green one dress").
  if (/\b(my\s+)?handle\s+(at|is at)\s+@?[\w.]{3,}/i.test(honest)) return true;
  if (/\bfind\s+@?[\w.]{3,}\s+everywhere\b/i.test(honest)) return true;
  if (/\b(details|contact|number|phone|handle)\s+(is\s+)?in\s+(the\s+|my\s+)?(photo|picture|image)(?!\s+frame\b)\b/i.test(honest)) return true;
  if (/\b(see|check)\s+(the\s+|my\s+)?(photo|picture|image)\s+for\s+(my\s+)?(details|contact|number|phone|handle)\b/i.test(honest)) return true;
  if (/\bpay\s+(me\s+)?direct\b[^.]{0,30}\b(save|cheaper|no fee|no fees|less|discount)\b/i.test(honest)) return true;
  if (/\b(opay|palmpay|moniepoint|kuda)\s+@?(?!(app|account|login|themed|style|shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|pos|agent|stand|shop|store|branch|office|area|junction|gate)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(green one|chat app|bank app)\s+@?(?!(app|account|login|tutorial|guide|themed|style|shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|phone|case|cover)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  // Morning 2026-12-28 (N-Z slice): bare transfer + account number,
  // and name-before-platform for discord/imo/opay.
  if (/\btransfer\s+\d[\d\s-]{7,}\d\b/i.test(honest)) return true;
  if (/\b[\w.]{3,}\s+(discord|imo|opay)\b(?!\s+(server|state|app|hoodie|shirt|dress|bag|cap|top|skirt|sneakers|themed|style)\b)/i.test(honest)) return true;
  // Night 2026-12-28 bypasses: more banks, dotted platforms,
  // payment handles, direct-pay / dm-for-number lures.
  const banks = "(wema|fidelity|stanbic( ibtc)?|union bank|sterling|ecobank|polaris|providus|jaiz|keystone|heritage|unity bank|suntrust|titan|globus|premium trust|optimus|parallex|signature|lotus)";
  if (new RegExp("\\b" + banks + "\\b[^.]{0,20}\\d[\\d\\s-]{7,}\\d").test(honest)) return true;
  if (new RegExp("\\d[\\d\\s-]{8,}\\d\\s+" + banks + "\\b").test(honest)) return true;
  if (new RegExp("\\b(transfer|pay|send) to my " + banks + "\\b").test(honest)) return true;
  const dotted = honest.replace(/\b(?:[a-z]\.){2,}[a-z]\b/g, (m) => m.replace(/\./g, ""))
    .replace(/\b(tik|insta|whats|face|tele|snap)\.(tok|gram|app|book)\b/g, "$1$2");
  if (/\b(tiktok|instagram|insta|whatsapp|facebook|telegram|snapchat)\s+@?[\w.]{3,}/i.test(dotted)
      && !/\b(tiktok|instagram|insta|whatsapp|facebook|telegram|snapchat)\s+(dress|shirt|shoes|bag|cap|hoodie|book|app|themed|style|top|skirt|gown|sneakers|ring|light|phone|case|cover|shop|filter|print|photo|picture|video|song|music|dance|trend|challenge|account|page|seller|buyer|only|please|me|here|bird|logo|tutorial|server|leggings|trouser|trousers|jacket)\b/i.test(dotted)) return true; // 2026-12-30 honest instagram-shop/snapchat-filter pass
  if (/\b(cash ?app|paypal|venmo|zelle|wise|revolut|payoneer|skrill|neteller)\s*(is\s+|[:@-]\s*)?@?(?!(app|account|login|themed|style|shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|tutorial|guide|choice|decision|buy|move|one|words|man|woman)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\bpay me direct(ly)?\b/i.test(honest)) return true;
  if (/\b(dm|message|chat) (me )?for (my )?(number|phone|contact|whatsapp|details)\b/i.test(honest)) return true;
  // Night 2026-12-29 bypasses: name-before-platform for every
  // platform ("richard123 telegram/ig/wa/tg"), bare union/unity
  // bank + account, bare "pay <account>", bare email name
  // ("email: richard123", "my mail is richard123"), spaced
  // dot-TLD shop/store/online/app. Product words still pass
  // ("new tiktok dress", "the instagram app").
  if (/\b[\w.]{3,}\s+(telegram|instagram|tiktok|facebook|twitter|whatsapp|snapchat|ig|wa|tg)\b(?!\s+(dress|shirt|shoes|bag|cap|hoodie|book|app|themed|style|top|skirt|gown|sneakers|ring|light|phone|case|cover|filter|photo|picture|video|song|music|dance|trend|challenge|account|page|shop|seller|buyer|only|please|bird|logo|tutorial|server|leggings|trouser|trousers|jacket|marketplace|state)\b)/i.test(honest)) return true;
  if (/\b(union|unity)\b[^.]{0,15}\d[\d\s-]{7,}\d/i.test(honest)) return true;
  if (/\b\d[\d\s-]{8,}\d\s+(union|unity)\b/i.test(honest)) return true;
  if (/\bpay\s+\d[\d\s-]{7,}\d\b/i.test(honest)) return true;
  if (/\b(my\s+)?(e-?mail|mail)(?:\s*[:@-]\s*|\s+is\s+)@?(?!(broken|invalid|wrong|sent|received|app|account|login|address|here|support|delivery|box)\b)[\w.+-]{3,}/i.test(honest)) return true;
  if (/\b[\w-]+\s+\.\s*(shop|store|online|app)\b/i.test(honest)) return true; // "richard . shop" (space before dot, so "firm. Shop opens" passes)
  if (/\b[\w-]*\d[\w-]*\s*\.\s+(shop|store|online|app)\b/i.test(honest)) return true; // "richard123. shop"
  if (/[\w-]+\s*(\(dot\)|\[dot\])\s*(shop|store|online|app)\b/i.test(honest)) return true;
  // Night 2026-12-30 bypasses. Digit-bearing handles for the new
  // platforms/banks so honest words pass ("messenger bag",
  // "icloud storage", "gtb account"); pointers need no digit.
  if (/\b(messenger|proton|icloud)\s+(is\s+)?@?[\w.]*\d[\w.]*/i.test(honest)) return true;
  if (/\b(messenger|proton|icloud)\s*[:@-]\s*@?(?!(bag|storage|account|app|login|themed|style|shirt|dress)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/[\w-]+\s*(\[\.\]|\(\.\)|\{\.\})\s*(com|net|org|ng|io|co|me|shop|store|online|app)\b/i.test(honest)) return true; // richard[.]com
  if (/\be\s+mail\s+(is\s+)?@?[\w.]*\d[\w.]*/i.test(honest)) return true; // "e mail richard123"
  if (/\bbank transfer\s+(is\s+)?@?[\w.]*\d[\w.]*/i.test(honest)) return true;
  if (/\baccount name\s+(is\s+)?(?!(printed|wrong|invalid|missing|here|on|in)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(bio|profile)( link)? has (my )?(number|phone|contact|details)\b/i.test(honest)) return true;
  if (/\b(see|check)\s+(my\s+)?page\s+for\s+(my\s+)?(number|phone|contact|handle|whatsapp)\b/i.test(honest)) return true;
  if (/\bdiscord\s*\.?\s*gg\b/i.test(honest)) return true; // discord gg invite
  if (/\b[\w.]{3,}\s+on\s+(instagram|ig|tiktok|telegram|twitter|facebook|discord|snapchat)\b/i.test(spaced)) return true; // "r i c h a r d on instagram"
  if (/\bgtb\s+(is\s+)?@?(?!(app|account|login|bank|themed|style|shirt|dress|bag|cap|hoodie|book|top|area|junction|gate|road|street|branch|office|pos|agent|side|front)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(?!(transfer|pay|paid|send|sent|bank|my|the|to|via|using|for|meet|near|at|around|opposite|beside)\b)[a-z][\w.]{2,}\s+gtb\b/i.test(honest)) return true; // 2026-12-31: "meet for gtb" is a place
    // Morning 2026-12-31 pidgin bypasses: na/dey connectors walked
  // past every English-connector rule ("my handle na richard",
  // "number dey my bio", "move am outside make e cheap"). Anchored
  // so honest pidgin passes ("na new phone", "e dey work well").
  if (/\b(my\s+)?(handle|username|user name)\s+(na|dey)\s+@?[\w.]{3,}/i.test(honest)) return true;
  if (/\bna\s+@?[\w.]{3,}\s+be\s+(my\s+)?(ig|insta|instagram|tiktok|telegram|whatsapp|handle|username|snap|snapchat|facebook|fb|twitter|x|discord|youtube|yt)\b/i.test(honest)) return true;
  if (/\b(ig|insta|instagram|tiktok|telegram|whatsapp|snap|snapchat|facebook|fb|twitter|discord|youtube|yt|twitch|linkedin|github)\s+na\s+@?(?!(themed|style|dress|shirt|bag|cap|hoodie|book|top|skirt|sneakers|app|account|page|shop|seller|buyer|only|please|here|tutorial|video|channel)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(number|phone|contact|details|handle|link)\s+dey\s+(my\s+|the\s+)?(bio|profile|photo|picture|image|page)\b/i.test(honest)) return true;
  if (/\b(my\s+)?(gmail|yahoo|outlook|hotmail|e-?mail|mail)\s+na\s+@?(?!(app|account|login|broken|wrong|sent|received)\b)[\w.+-]{3,}/i.test(honest)) return true;
  if (/\b(move|carry|take|continue)\s+(am|it|this|the deal|the chat)?\s*outside\b[^.]{0,30}\b(cheap|cheaper|save|no fee|no fees|less|discount|better price)\b/i.test(honest)) return true;
  if (/\b(cheap|cheaper|save|no fee|no fees)\b[^.]{0,30}\b(move|carry|take)\s+(am|it)?\s*outside\b/i.test(honest)) return true;
  // 2026-12-31: bare bank handle for the other banks (fidelity
  // richard123 passed; only opay-class + gtb were covered) and
  // youtube/yt/twitch/linkedin/github handles. Digit or connector
  // required so "youtube tutorial" / "fidelity bank" pass.
  if (/\b(fidelity|wema|sterling|ecobank|polaris|providus|keystone|heritage|jaiz|lotus|globus|titan|suntrust|parallex|optimus|signature|stanbic)\s+(is\s+|na\s+)?@?[\w.]*\d[\w.]*/i.test(honest)) return true;
  if (/\b(fidelity|wema|sterling|ecobank|polaris|providus|keystone|heritage|jaiz|lotus|globus|titan|suntrust|parallex|optimus|signature|stanbic)\s*[:@-]\s*@?(?!(bank|app|account|login|branch|area|junction|gate)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(youtube|yt|twitch|linkedin|github)\s+(is\s+)?@?[\w.]*\d[\w.]*/i.test(honest)) return true;
  if (/\b(my\s+)?(youtube|yt|twitch|linkedin|github|channel)\s*(is\s+|na\s+|[:@-]\s*)@?(?!(tutorial|video|videos|app|account|page|themed|style|shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|music|song|dance|trend|challenge|only|please|here|tv|news|live|stream|gaming|game|games|football|comedy|skit|skits|cooking|food|recipes|baking|fitness|fashion|beauty|study|school|travel|movies|anime|books|tech|art)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b[\w.]{3,}\s+on\s+(youtube|yt|twitch|linkedin|github)\b/i.test(honest)) return true;
  // Night 2026-12-31 bypasses: digits/QR hidden in the photo,
  // search-me-elsewhere, green chat / wa me, proton/icloud mail,
  // split phone ("first 4 digits 0803 last 4 4567"). Anchored so
  // honest photo talk passes ("photo has my item", "scan qr on
  // the box label" needs a chat/contact word to trip).
  if (/\b(digits|number|phone|contact|handle)\s+(dey|for|in|on)\s+(my\s+|the\s+)?(photo|picture|image)\b/i.test(honest)) return true;
  if (/\b(photo|picture|image)\s+(has|get|carry|contains?)\s+(my\s+)?(digits|number|phone|contact|handle)\b/i.test(honest)) return true;
  if (/\b(check|see|look at)\s+(the\s+|my\s+)?(photo|picture|image)\s+for\s+(my\s+)?digits\b/i.test(honest)) return true;
  if (/\b(scan|qr( code)?)\b[^.]{0,40}\b(chat|message|contact|whatsapp|number|phone)\b/i.test(honest)
      && /\b(photo|picture|image|qr|scan)\b/i.test(honest)) return true;
  if (/\bsearch\s+@?[\w.]{3,}\s+(online|everywhere|on google)\b/i.test(honest)) return true;
  if (/\b(?!search\b|find\b|quality\b|best\b|cheap\b|deals\b)@?[\w.]{3,}\s+everywhere\b/i.test(honest) && !/\b(available|delivery|ships?|selling|found|search|find)\s+everywhere\b/i.test(honest)) return true; // 2027-01-02: "search everywhere for quality" is honest
  if (/\bmy name\s+(na|is)\s+@?[\w.]{3,}\s+(for|on)\s+(all|every)\s+apps?\b/i.test(honest)) return true;
  if (/\bgreen chat\s+@?(?!(themed|style|shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|app|tutorial|guide)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\bwa me\s+@?[\w.]{3,}/i.test(honest)) return true;
  if (/\b(proton|icloud)\s+mail\s+@?(?!(app|account|login|themed|style|shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|storage)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\bmail me\s+@?[\w.]*\d[\w.]*/i.test(honest)) return true;
  if (/\bfirst\s+\d+\s+digits?\b[^.]{0,40}\blast\s+\d+\b/i.test(honest)) return true;
  // 2027-01-01 bypasses: whats4pp / tgram + bare handle, mail +
  // digit handle, split "disc ord", photo-pointer phrases.
  // Product/topic words still pass ("tgram tutorial",
  // "disc ord shirt", "second photo has my item").
  if (/\bwhats4pp\s*[:@-]?\s*@?(?!(phone|case|cover|themed|style|worthy|app|shirt|shoes|dress|bag|hoodie|top|skirt|sneakers|cap|tutorial)\b)[\w.]{3,}/i.test(honest)) return true;
  if (/\btgram\s+@?(?!(tutorial|app|themed|style|shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|channel|group|link)\b)[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(my\s+)?mail\s+(is\s+)?@?[a-z][\w.+-]*\d[\w.+-]*/i.test(honest)) return true;
  if (/\bdisc\s+ord\s*[:@-]?\s*@?(?!(shirt|dress|bag|cap|hoodie|book|top|skirt|sneakers|themed|style|app|server|tutorial)\b)[\w.]{3,}/i.test(honest)) return true;
  if (/\b(second|2nd|next|last|other)\s+(photo|picture|image)\b[^.]{0,30}\b(digits|number|phone|contact|handle|whatsapp|details)\b/i.test(honest)) return true;
  if (/\b(photo|picture|image)\s+for\s+(my\s+)?(digits|number|phone|contact|handle)\b/i.test(honest)) return true;
  // Night check 2027-01-01: spelled-out bank account (folded digits
  // were only phone-tested), pidgin bank handle, send-to-my-account
  // name, reversed photo pointer.
  if (/\b(gtbank|gtb|opay|palmpay|moniepoint|kuda|access|uba|zenith|first ?bank|union|wema|fidelity|account)\b[^.]{0,25}\d[\d\s-]{8,}\d/i.test(digits)) return true;
  if (/\b(opay|palmpay|moniepoint|kuda|gtb|gtbank)\s+(na|dey)\s+@?[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\bsend\s+(money\s+)?to\s+my\s+(opay|palmpay|moniepoint|kuda|gtb|gtbank|access|uba|zenith|bank)\s+account\s+[a-z][\w.]{2,}/i.test(honest)) return true;
  if (/\b(digits|number|phone|contact|handle|details)\s+dey\s+(second|2nd|next|last|other|first)\s+(photo|picture|image)\b/i.test(honest)) return true;
  // 2027-01-02 bypasses: transposed platform spellings + handle,
  // "(watsap|whatsap|wahtsapp) me", "(email|mail|text|call|ping)
  // me (at) handle", profile/page link pointers, tinyurl. Product
  // words and honest adverbs still pass ("call me back",
  // "text me later", "link in my profile picture frame" above).
  // NOTE: DB mirror needed in SQL103 (parent handles).
  if (/\b(wahtsapp|whatssapp|wazapp|telegrm|instgram|tiktk|snapcht|discrod)\s*[:@-]?\s*@?(?!(themed|style|worthy|dress|shirt|shoes|bag|cap|hoodie|book|top|skirt|gown|sneakers|app|server|tutorial|ring|light|phone|case|cover|filter|photo|picture|video|song|music|dance|trend|challenge|account|page|shop|seller|buyer|only|please|here|bird|logo|leggings|trouser|trousers|jacket)\b)[\w.]{3,}/i.test(honest)) return true;
  if (/\b(watsap|whatsap|wahtsapp|whatssapp|wazapp)\s+me\b/i.test(honest)) return true;
  if (/\b(email|mail|text|call|ping)\s+me\s+(at\s+)?@?(?!(back|later|soon|here|now|please|today|tomorrow|when|if|once|home|first|anytime|directly|outside|the|a|an|my|this|that|for|about|on|in)\b)[\w.+-]{3,}/i.test(honest)) return true;
  if (/\b(link|links)\s+(in|on|at)\s+(my\s+|the\s+)?(profile|page)\b/i.test(honest)) return true;
  if (/\b(my\s+)?(profile|page)\s+link\b/i.test(honest)) return true;
  if (/\b(check|see|visit|open|go to)\s+(my\s+|the\s+)?(profile|page)\s+(link|for\s+(my\s+)?(number|phone|contact|handle|whatsapp|details))\b/i.test(honest)) return true;
  if (/\b(profile|page)\s+has\s+(my\s+|the\s+)?(link|number|phone|contact|handle|details)\b/i.test(honest)) return true;
  if (/\btinyurl(\.com)?\b/i.test(honest)) return true;
  return false;
}
