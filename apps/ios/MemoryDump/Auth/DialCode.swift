import Foundation
import PhoneNumberKit

struct DialCode: Identifiable, Hashable {
  let region: String
  let code: String
  let name: String

  init(region: String, code: String) {
    self.region = region
    self.code = code
    name = Locale.current.localizedString(forRegionCode: region) ?? region
  }

  var id: String { region }
  var flag: String {
    String(String.UnicodeScalarView(region.unicodeScalars.compactMap { Unicode.Scalar(0x1F1A5 + $0.value) }))
  }

  func number(_ typed: String) -> String? {
    let digits = Self.digits(typed)
    if Self.hasOwnCode(typed) { return Self.e164("+" + digits, region: region) }
    // libphonenumber keeps a repeated code whenever the whole is a possible
    // number too, as it is where numbers come in many lengths (Germany,
    // Sweden, Indonesia). The code was just picked, so read its repeat as one.
    if digits.hasPrefix(code), let number = Self.e164(String(digits.dropFirst(code.count)), region: region) {
      return number
    }
    return Self.e164(digits, region: region)
  }

  private static func e164(_ number: String, region: String) -> String? {
    guard let parsed = try? numbers.parse(number, withRegion: region, ignoreType: true) else { return nil }
    return numbers.format(parsed, toType: .e164)
  }

  static func split(_ number: String) -> (country: DialCode, national: String)? {
    guard let parsed = try? numbers.parse(number, withRegion: local.region, ignoreType: true) else { return nil }
    let region = numbers.getRegionCode(of: parsed) ?? numbers.mainCountry(forCode: parsed.countryCode)
    guard let country = all.first(where: { $0.region == region }) else { return nil }
    return (country, numbers.format(parsed, toType: .national))
  }

  static let refusal = "That doesn’t look like a phone number. Check the country code and the digits."

  private static let numbers = PhoneNumberUtility()

  static func digits(_ text: String) -> String {
    text.compactMap(\.wholeNumberValue).filter { $0 < 10 }.map(String.init).joined()
  }

  /// A number copied from Contacts has invisible marks around it, so
  /// this looks at the first plus or digit, not the first character.
  static func hasOwnCode(_ typed: String) -> Bool {
    let plus: Set<Character> = ["+", "＋"]
    guard let first = typed.first(where: { plus.contains($0) || $0.wholeNumberValue != nil }) else { return false }
    return plus.contains(first)
  }

  static let all: [DialCode] = numbers.allCountries()
    .filter { $0.count == 2 }
    .compactMap { region in numbers.countryCode(for: region).map { DialCode(region: region, code: String($0)) } }
    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

  static var local: DialCode {
    let region = Locale.current.region?.identifier
    return all.first { $0.region == region } ?? DialCode(region: "US", code: "1")
  }

  static func matching(_ query: String) -> [DialCode] {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard !query.isEmpty else { return all }
    let code = digits(query)
    return all.filter { $0.name.localizedStandardContains(query) || (!code.isEmpty && $0.code.hasPrefix(code)) }
  }
}
