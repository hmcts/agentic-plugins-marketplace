# PII redaction rules read by pii-guard.sh, which prepends this file to its jq program.
# Regexes are Oniguruma, as in jq, and the definitions stay valid in jq 1.6.
#
# One set, applied only to sources that can hold real data (see pii-guard.sh); local and test
# sources are not redacted at all. NINO, email and DOB labels match case-insensitively; postcodes
# match upper case only. The set replaces:
#
#            [NINO]        UK National Insurance number. First letter not D F I Q U V, second
#                          letter not D F I O Q U V, prefix not BG GB NK KN TN NT or ZZ, six digits
#                          (spaces allowed between pairs), suffix A-D. HMRC's QQ123456C example
#                          therefore survives.
#            [NHS_NUMBER]  10 digits, or 3-3-4 with spaces or dashes, passing the modulus-11 check.
#                          Unspaced numbers must start 3-9, which keeps epoch timestamps out.
#            [CARD]        13-19 digits (4-4-4-n or 4-6-5 groups allowed) passing Luhn and
#                          starting 2-6, which keeps epoch timestamps and CCD references out.
#            [CASE_REF]    16 digits, or 4-4-4-4 with dashes or spaces, passing Luhn as CCD references do.
#                          Runs before [CARD] so a reference is not reported as a card.
#            [PHONE]       UK mobile (07...), landline (01, 02, 03...), and +44 or 0044 forms.
#                          Digits may be separated by single spaces or dashes, and the area code
#                          may be in brackets.
#            [POSTCODE]    UK postcode.
#            [EMAIL]       Any address except the allowlist in email_allowed below.
#            [DOB]         A date directly after a dob, date of birth or birth date label, or
#                          the value of an object key with such a name. Labels may be camelCase
#                          (applicantDateOfBirth).
#
# Strings that are base64 payloads (200+ characters of the base64 alphabet with no whitespace, mixing
# upper and lower case and holding a digit, or a mixed-case base64-alphabet value of a base64 or
# data key) are left untouched.

def digits: gsub("[^0-9]"; "") | explode | map(. - 48);

def luhn_ok:
  digits | reverse
  | to_entries
  | map(if .key % 2 == 1 then (.value * 2 | if . > 9 then . - 9 else . end) else .value end)
  | add % 10 == 0;

def nhs_ok:
  digits as $d
  | if ($d | length) != 10 then false
    else
      ([range(0; 9) | $d[.] * (10 - .)] | add) as $s
      | (11 - ($s % 11) | if . == 11 then 0 else . end) as $c
      | $c < 10 and $c == $d[9]
    end;

def nino_ok:
  gsub(" "; "") | (.[0:2] | ascii_upcase) as $p
  | ["BG", "GB", "NK", "KN", "TN", "NT", "ZZ"] | index($p) | not;

def digit_len: digits | length;

def email_allowed:
  split("@") | last | ascii_downcase
  | test("^(([a-z0-9.-]+\\.)?(hmcts\\.net|gov\\.uk|example\\.(com|org|net)|test|example|invalid|localhost|local|test\\.com|test\\.org)|mailnesia\\.com|mailinator\\.com|users\\.noreply\\.github\\.com|noreply\\.github\\.com|[0-9]+x\\.(png|jpe?g|gif|svg|webp))$");

def dob_label: "(?:(?<![A-Za-z])|(?-i:(?<=[a-z])(?=[A-Z])))(?:dob|d\\.o\\.b\\.?|date[ _-]?of[ _-]?birth|birth[ _-]?(?:date|day)?|born)(?![A-Za-z])";

def dob_date:
  "\\d{4}-\\d{2}-\\d{2}(?:T[0-9:.Z+-]*)?"
  + "|\\d{1,2}[/.-]\\d{1,2}[/.-]\\d{2,4}"
  + "|\\d{1,2}(?:st|nd|rd|th)?[ \\t]+(?:of[ \\t]+)?(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*,?[ \\t]+\\d{2,4}"
  + "|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*[ \\t]+\\d{1,2}(?:st|nd|rd|th)?,?[ \\t]+\\d{4}";

def sub_checked($re; $ph; test_f):
  if test($re; "i") then gsub("(?<n>" + $re + ")"; if (.n | test_f) then $ph else .n end; "i") else . end;

def sub_plain($re; $ph):
  if test($re) then gsub($re; $ph) else . end;

def sub_dob:
  if test(dob_label; "i") then
    gsub("(?<l>" + dob_label + "[ \\t:=\"'(\\[]{0,8}(?:on[ \\t]+)?)(?<d>" + dob_date + ")"; .l + "[DOB]"; "i")
  else . end;

def redact_full:
  sub_dob
  | sub_checked("(?<![0-9])[0-9]{16}(?![0-9])|(?<![0-9A-Za-z-])[0-9]{4}-[0-9]{4}-[0-9]{4}-[0-9]{4}(?![0-9A-Za-z-])|(?<![0-9A-Za-z-])[0-9]{4} [0-9]{4} [0-9]{4} [0-9]{4}(?![0-9A-Za-z-])"; "[CASE_REF]"; luhn_ok)
  | sub_checked("(?<![A-Za-z0-9])[ABCEGHJKLMNOPRSTWXYZ][ABCEGHJKLMNPRSTWXYZ] ?[0-9]{2} ?[0-9]{2} ?[0-9]{2} ?[A-D](?![A-Za-z0-9])"; "[NINO]"; nino_ok)
  | sub_checked("(?<![0-9])[2-6][0-9]{12,18}(?![0-9])|(?<![0-9])[2-6][0-9]{3}[ -][0-9]{4}[ -][0-9]{4}[ -][0-9]{1,7}(?![0-9])|(?<![0-9])3[47][0-9]{2}[ -][0-9]{6}[ -][0-9]{5}(?![0-9])"; "[CARD]"; (digit_len as $l | $l >= 13 and $l <= 19 and luhn_ok))
  | sub_checked("(?<![0-9])[3-9][0-9]{9}(?![0-9])|(?<![0-9])[0-9]{3}[ -][0-9]{3}[ -][0-9]{4}(?![0-9])"; "[NHS_NUMBER]"; nhs_ok)
  | sub_plain("(?<![0-9A-Za-z+])(?:(?:(?:\\+|00)44[ -]?(?:\\(0\\)[ -]?)?|0(?![1237]-[0-9]{2}-[0-9]{2}))[1237](?:[ -]?[0-9]){9}|\\(0[1237][0-9]{1,3}\\)[ -]?[0-9](?:[ -]?[0-9]){5,7})(?![0-9])"; "[PHONE]")
  | sub_checked("[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*\\.[A-Za-z]{2,}"; "[EMAIL]"; email_allowed | not)
  | sub_plain("(?<![A-Za-z0-9+/])[A-Z]{1,2}[0-9][0-9A-Z]? ?[0-9][ABD-HJLNP-UW-Z]{2}(?![A-Za-z0-9+/])"; "[POSTCODE]");

def redact_dob_value: gsub(dob_date; "[DOB]"; "i");

# A base64 payload (image, PDF) must not be rewritten by the patterns. It has no whitespace, so a
# column of values one per line is not one.
def b64_alphabet: test("\\A[A-Za-z0-9+/=]+\\z") and test("[a-z]") and test("[A-Z]");
def b64_text: b64_alphabet and test("[0-9]");

def redact_tree:
  def r: redact_full;
  # Chunks keep a long line cheap to scan. Each ends at the end of the line or at the last whitespace
  # in a 1500-character window, which the patterns treat as a boundary. Whitespace that is not
  # between two alphanumerics is preferred, as a value with a space in it (07700 900123) is only
  # ever spaced between alphanumerics. A window with none falls back to a delimiter, then to a hard
  # cut.
  def long: [scan(".{1,1500}\\z|.{0,1499}(?:(?<![A-Za-z0-9])\\s|\\s(?![A-Za-z0-9]))|.{0,1499}\\s|.{1,1499}[,;}\\]]|.{1,1500}")] | map(r) | join("");
  def w:
    if type == "object" then
      with_entries(
        if (.key | test("^(base64|data)$"; "i")) and (.value | type) == "string" and (.value | length) >= 16 and (.value | b64_alphabet)
        then .
        elif (.key | test(dob_label; "i")) and (.value | type) == "string"
        then .value |= redact_dob_value
        else .value |= w end)
    elif type == "array" then map(w)
    elif type == "string" then (if length >= 200 and b64_text then . else split("\n") | map(if length > 2000 then long else r end) | join("\n") end)
    else . end;
  w;
