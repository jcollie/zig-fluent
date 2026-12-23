// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//
//  The C API, wrapped in Swift.
//
//  This is the file the macOS example exists for. `include/fluent.h` states
//  its ownership rules in prose -- a handle is freed with the `_free` function
//  of its own type, text the library returns belongs to the caller and is
//  freed with `fluent_string_free`, nothing that is passed in is retained --
//  and the question is whether those rules survive contact with a language
//  that manages memory for you. They do, and this is what that looks like:
//  one `final class` per handle, one `deinit` per `_free`, and a `defer` at
//  every point where a returned string is turned into a `String`.
//
//  Nothing above this file ever sees a pointer.
//

import CFluent
import Foundation

// MARK: - Text

/// A string the library returned, as a Swift `String`, freed on the way out.
///
/// `fluent_string_len` rather than `strlen`: an `.ftl` file is bytes, so a
/// translation is entitled to contain a NUL, and `String(cString:)` would stop
/// at it. Decoding the exact byte count keeps whatever the translator wrote.
private func take(_ text: UnsafeMutablePointer<CChar>?) -> String? {
	guard let text else { return nil }
	defer { fluent_string_free(text) }
	let bytes = UnsafeRawBufferPointer(start: text, count: fluent_string_len(text))
	return String(decoding: bytes, as: UTF8.self)
}

extension fluent_tag {
	/// The tag as a `String`, such as "sr-Latn-RS".
	///
	/// Not named `text`, which is what the C structure calls the array
	/// itself: a C array of `char` arrives in Swift as a tuple of thirteen
	/// `CChar`s under that name, and an extension cannot add a second
	/// member beside it.
	public var string: String {
		withUnsafeBytes(of: self) { raw in
			String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
		}
	}
}

// MARK: - The library itself

public enum Fluent {
	/// The library version, such as "0.1.0".
	public static var version: String { String(cString: fluent_version()) }

	/// The locales this user would like, best first.
	///
	/// On macOS this reads `AppleLanguages` out of the preferences rather
	/// than the environment, because an application started from the Finder
	/// has no `LANG` -- with the environment still winning where it says
	/// anything, since a shell that sets `LANG` was set up on purpose.
	public static func preferredLocales(limit: Int = 8) -> [String] {
		var tags = [fluent_tag](repeating: fluent_tag(), count: limit)
		let found = tags.withUnsafeMutableBufferPointer { buffer in
			fluent_preferred_locales(buffer.baseAddress, limit)
		}
		return tags.prefix(found).map(\.string)
	}

	/// The locales in a colon-separated list, as `LANGUAGE` is written.
	public static func locales(inList list: String, limit: Int = 8) -> [String] {
		var tags = [fluent_tag](repeating: fluent_tag(), count: limit)
		let found = tags.withUnsafeMutableBufferPointer { buffer in
			list.withCString { fluent_locales_from_list($0, buffer.baseAddress, limit) }
		}
		return tags.prefix(found).map(\.string)
	}

	/// Which of the `available` locales serve the `requested` ones, as
	/// indices into `available`, best first: a fallback chain, to format with
	/// the first and ask the next when a message is missing.
	///
	/// The matching is the library's -- the same tag, then a broader one in
	/// the same script, then what CLDR's likely subtags say a tag means
	/// (`ko` is `ko-KR`), then another region of the same language and
	/// script -- and a different script never matches. `defaultIndex`, the
	/// language the application is written in, ends the chain if nothing has
	/// put it there already. A tag that does not parse never matches.
	public static func negotiate(
		_ requested: [String], among available: [String], defaultIndex: Int? = nil
	) -> [Int] {
		guard !available.isEmpty else { return [] }

		// Never an empty buffer, whose base address is null: the library's
		// side takes these as pointers that are never null, and only the
		// length says there is nothing behind one.
		let wanted = requested.isEmpty ? [fluent_tag()] : requested.map(tag)
		let have = available.map(tag)
		var order = [Int](repeating: 0, count: available.count)

		// `FLUENT_NO_DEFAULT` is `(size_t)-1`, a cast Swift does not import
		// as a constant; `size_t` is `Int` here, so it is -1.
		let found = wanted.withUnsafeBufferPointer { wanted in
			have.withUnsafeBufferPointer { have in
				order.withUnsafeMutableBufferPointer { order in
					fluent_negotiate(
						wanted.baseAddress, requested.count,
						have.baseAddress, have.count,
						defaultIndex ?? -1,
						order.baseAddress, order.count)
				}
			}
		}
		return Array(order.prefix(found))
	}

	/// Which way text in a locale runs, from the script it is written in.
	public enum Direction { case leftToRight, rightToLeft }

	/// Which way `locale`'s script runs: what a window's layout direction
	/// is set from, so that the whole interface mirrors and not only the
	/// text in it. A tag that does not parse is left to right.
	public static func direction(of locale: String) -> Direction {
		var tag = tag(locale)
		return fluent_tag_direction(&tag) == FLUENT_DIRECTION_RTL ? .rightToLeft : .leftToRight
	}

	/// A tag as the C API holds it, or an empty one -- which matches
	/// nothing -- when `text` is not a language tag.
	private static func tag(_ text: String) -> fluent_tag {
		var tag = fluent_tag()
		_ = text.withCString { fluent_tag_parse($0, &tag) }
		return tag
	}
}

// MARK: - Formatting options

/// How a number should be written, layered over what its locale says.
///
/// Every option starts unset, so the locale decides, and an application sets
/// only what it cares about. Digit counts are clamped to what the library
/// takes; one it cannot honor is ignored rather than refused.
public struct NumberOptions {
	public enum Style { case decimal, percent, currency }
	public enum CurrencyDisplay { case symbol, narrowSymbol, code, name }
	/// Whether a select expression counts the number or ranks it: `[one]`
	/// means "1 file" counted, and "1st" ranked.
	public enum PluralKind { case cardinal, ordinal }

	public var style: Style = .decimal
	public var minimumIntegerDigits: Int?
	public var minimumFractionDigits: Int?
	public var maximumFractionDigits: Int?
	public var minimumSignificantDigits: Int?
	public var maximumSignificantDigits: Int?
	public var usesGrouping = true
	/// The ISO 4217 code, such as "EUR". Required for the currency style.
	public var currency: String?
	public var currencyDisplay: CurrencyDisplay = .symbol
	/// What to write where the pattern puts the currency, such as "€":
	/// which of a currency's names applies is the locale's question, so the
	/// caller answers it.
	public var currencyText: String?
	/// How many fraction digits the currency normally takes; two when unset.
	public var currencyDigits: Int?
	public var pluralKind: PluralKind = .cardinal

	public init() {}

	/// Call `body` with these options as the C API's struct, alive for the
	/// duration of the call and no longer -- which is all the library needs,
	/// since it copies the two strings.
	func withCOptions<R>(_ body: (UnsafePointer<fluent_number_options>) -> R) -> R {
		// Allocated rather than a local, and by stride: Swift's `size` for
		// an imported struct leaves out the tail padding C's `sizeof`
		// counts, and the library writes `sizeof` bytes.
		let options = UnsafeMutablePointer<fluent_number_options>.allocate(capacity: 1)
		defer { options.deallocate() }
		fluent_number_options_init(options, MemoryLayout<fluent_number_options>.stride)

		options.pointee.style = switch style {
		case .decimal: FLUENT_NUMBER_DECIMAL
		case .percent: FLUENT_NUMBER_PERCENT
		case .currency: FLUENT_NUMBER_CURRENCY
		}
		options.pointee.minimum_integer_digits = digits(minimumIntegerDigits)
		options.pointee.minimum_fraction_digits = digits(minimumFractionDigits)
		options.pointee.maximum_fraction_digits = digits(maximumFractionDigits)
		options.pointee.minimum_significant_digits = digits(minimumSignificantDigits)
		options.pointee.maximum_significant_digits = digits(maximumSignificantDigits)
		options.pointee.use_grouping = usesGrouping
		options.pointee.currency_display = switch currencyDisplay {
		case .symbol: FLUENT_CURRENCY_SYMBOL
		case .narrowSymbol: FLUENT_CURRENCY_NARROW_SYMBOL
		case .code: FLUENT_CURRENCY_CODE
		case .name: FLUENT_CURRENCY_NAME
		}
		options.pointee.currency_digits = digits(currencyDigits)
		options.pointee.plural_kind = pluralKind == .ordinal ? FLUENT_PLURAL_ORDINAL : FLUENT_PLURAL_CARDINAL

		return withOptionalCString(currency) { code in
			withOptionalCString(currencyText) { text in
				options.pointee.currency = code
				options.pointee.currency_text = text
				return body(options)
			}
		}
	}
}

/// How a moment should be written. Every option starts unset; nothing at all
/// set writes year, month and day.
///
/// `dateStyle` and `timeStyle` are whole presets, and when either is set the
/// individual fields are ignored, as ECMA-402 specifies.
public struct DateTimeOptions {
	public enum Style { case full, long, medium, short }
	public enum Width { case narrow, short, long }
	public enum Numeric { case numeric, twoDigit }
	public enum MonthWidth { case numeric, twoDigit, narrow, short, long }
	public enum ZoneName { case short, long, shortOffset, longOffset }

	public var dateStyle: Style?
	public var timeStyle: Style?
	public var weekday: Width?
	public var era: Width?
	public var year: Numeric?
	public var month: MonthWidth?
	public var day: Numeric?
	public var hour: Numeric?
	public var minute: Numeric?
	public var second: Numeric?
	public var fractionalSecondDigits: Int?
	public var dayPeriod: Width?
	/// `true` for a twelve-hour clock, `false` for twenty-four, `nil` to let
	/// the locale choose.
	public var hour12: Bool?
	public var timeZoneName: ZoneName?

	public init() {}

	func withCOptions<R>(_ body: (UnsafePointer<fluent_datetime_options>) -> R) -> R {
		let options = UnsafeMutablePointer<fluent_datetime_options>.allocate(capacity: 1)
		defer { options.deallocate() }
		fluent_datetime_options_init(options, MemoryLayout<fluent_datetime_options>.stride)

		func style(_ value: Style?) -> fluent_date_style {
			switch value {
			case nil: FLUENT_DATE_STYLE_UNSET
			case .full: FLUENT_DATE_STYLE_FULL
			case .long: FLUENT_DATE_STYLE_LONG
			case .medium: FLUENT_DATE_STYLE_MEDIUM
			case .short: FLUENT_DATE_STYLE_SHORT
			}
		}
		func width(_ value: Width?) -> fluent_width {
			switch value {
			case nil: FLUENT_WIDTH_UNSET
			case .narrow: FLUENT_WIDTH_NARROW
			case .short: FLUENT_WIDTH_SHORT
			case .long: FLUENT_WIDTH_LONG
			}
		}
		func numeric(_ value: Numeric?) -> fluent_numeric {
			switch value {
			case nil: FLUENT_NUMERIC_UNSET
			case .numeric: FLUENT_NUMERIC_NUMERIC
			case .twoDigit: FLUENT_NUMERIC_2_DIGIT
			}
		}

		options.pointee.date_style = style(dateStyle)
		options.pointee.time_style = style(timeStyle)
		options.pointee.weekday = width(weekday)
		options.pointee.era = width(era)
		options.pointee.year = numeric(year)
		options.pointee.month = switch month {
		case nil: FLUENT_MONTH_UNSET
		case .numeric: FLUENT_MONTH_NUMERIC
		case .twoDigit: FLUENT_MONTH_2_DIGIT
		case .narrow: FLUENT_MONTH_NARROW
		case .short: FLUENT_MONTH_SHORT
		case .long: FLUENT_MONTH_LONG
		}
		options.pointee.day = numeric(day)
		options.pointee.hour = numeric(hour)
		options.pointee.minute = numeric(minute)
		options.pointee.second = numeric(second)
		options.pointee.fractional_second_digits = digits(fractionalSecondDigits)
		options.pointee.day_period = width(dayPeriod)
		options.pointee.hour12 = switch hour12 {
		case nil: -1
		case false?: 0
		case true?: 1
		}
		options.pointee.time_zone_name = switch timeZoneName {
		case nil: FLUENT_ZONE_NAME_UNSET
		case .short: FLUENT_ZONE_NAME_SHORT
		case .long: FLUENT_ZONE_NAME_LONG
		case .shortOffset: FLUENT_ZONE_NAME_SHORT_OFFSET
		case .longOffset: FLUENT_ZONE_NAME_LONG_OFFSET
		}
		return body(options)
	}
}

/// A digit count as the C API takes one: -1 for unset, and anything else
/// clamped into an `int16_t`. The library ignores what it cannot honor.
private func digits(_ value: Int?) -> Int16 {
	guard let value, value >= 0 else { return -1 }
	return Int16(clamping: value)
}

/// `body` with `text` as a C string, or with `nil` when there is none.
private func withOptionalCString<R>(_ text: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
	guard let text else { return body(nil) }
	return text.withCString { body($0) }
}

// MARK: - Arguments

/// The values a message is formatted with.
///
/// Names and values are copied in, so nothing here has to outlive the call --
/// which is what lets these methods take ordinary Swift `String`s and `Date`s
/// and keep no reference to them.
public final class FluentArgs {
	let handle: OpaquePointer

	public init?() {
		guard let handle = fluent_args_new() else { return nil }
		self.handle = handle
	}

	deinit { fluent_args_free(handle) }

	public var count: Int { fluent_args_len(handle) }

	/// Forget every argument, keeping the memory for the next message.
	public func removeAll() { fluent_args_clear(handle) }

	/// A string argument goes over as a pointer and a length, not as a C
	/// string, because it is a body of text rather than a name and may be
	/// anything at all -- including, legitimately, something with a NUL in
	/// it. The bytes are copied, so this array can go out of scope here.
	@discardableResult
	public func set(_ name: String, to text: String) -> Bool {
		name.withCString { name in
			Array(text.utf8).withUnsafeBytes { raw -> Bool in
				guard let base = raw.bindMemory(to: CChar.self).baseAddress else {
					return fluent_args_set_string(handle, name, "", 0)
				}
				return fluent_args_set_string(handle, name, base, raw.count)
			}
		}
	}

	@discardableResult
	public func set(_ name: String, to value: Double) -> Bool {
		name.withCString { fluent_args_set_number(handle, $0, value) }
	}

	@discardableResult
	public func set(_ name: String, to value: Int) -> Bool {
		name.withCString { fluent_args_set_int64(handle, $0, Int64(value)) }
	}

	/// A decimal, kept exactly, which is what a price or a measurement wants
	/// and a `Double` cannot do for so much as 0.1.
	///
	/// Make one with `Decimal(string: "0.1")`: Swift reads a literal such as
	/// `let price: Decimal = 0.1` as a `Double` first. False, with nothing
	/// set, for a `Decimal` that is not a number, or one of 39 digits that the
	/// library has no room for.
	@discardableResult
	public func set(_ name: String, to value: Decimal) -> Bool {
		name.withCString { name in
			value.description.withCString { fluent_args_set_decimal(handle, name, $0) }
		}
	}

	/// A number written the way `options` asks, which a translation's own
	/// `NUMBER()` options are layered over: an amount handed in as a
	/// currency stays one.
	@discardableResult
	public func set(_ name: String, to value: Double, options: NumberOptions) -> Bool {
		name.withCString { name in
			options.withCOptions { fluent_args_set_number_with(handle, name, value, $0) }
		}
	}

	/// An integer written the way `options` asks.
	@discardableResult
	public func set(_ name: String, to value: Int, options: NumberOptions) -> Bool {
		name.withCString { name in
			options.withCOptions { fluent_args_set_int64_with(handle, name, Int64(value), $0) }
		}
	}

	/// A decimal written the way `options` asks.
	@discardableResult
	public func set(_ name: String, to value: Decimal, options: NumberOptions) -> Bool {
		name.withCString { name in
			value.description.withCString { text in
				options.withCOptions { fluent_args_set_decimal_with(handle, name, text, $0) }
			}
		}
	}

	/// A moment. The C API takes milliseconds since 1970, which is what a
	/// `Date` is once it has been asked the right question.
	@discardableResult
	public func set(_ name: String, to moment: Date) -> Bool {
		name.withCString {
			fluent_args_set_datetime(handle, $0, Self.epochMilliseconds(moment))
		}
	}

	/// A moment written the way `options` asks.
	@discardableResult
	public func set(_ name: String, to moment: Date, options: DateTimeOptions) -> Bool {
		name.withCString { name in
			options.withCOptions {
				fluent_args_set_datetime_with(handle, name, Self.epochMilliseconds(moment), $0)
			}
		}
	}

	private static func epochMilliseconds(_ moment: Date) -> Int64 {
		Int64((moment.timeIntervalSince1970 * 1000).rounded())
	}
}

// MARK: - Errors

/// What went wrong while adding a resource or formatting a message.
///
/// None of it stops anything: a message with a bad reference still formats,
/// with the unresolved part written as `{$name}` so that the sentence around
/// it survives and the gap is obvious. The list is collected for whoever wants
/// to know -- a test, a lint mode, a log.
public final class FluentErrors {
	let handle: OpaquePointer

	public init?() {
		guard let handle = fluent_errors_new() else { return nil }
		self.handle = handle
	}

	deinit { fluent_errors_free(handle) }

	public var count: Int { fluent_errors_len(handle) }

	/// The list only ever grows, so this is what tells one operation's
	/// errors from the next's.
	public func removeAll() { fluent_errors_clear(handle) }

	public func kind(at index: Int) -> fluent_error_kind {
		fluent_errors_kind(handle, index)
	}

	/// The error as a sentence, such as "unknown variable: $count".
	///
	/// Read it while what it talks about is still alive: an error borrows
	/// the name it names, from the resource that was parsed or from the
	/// arguments a message was formatted with.
	public func message(at index: Int) -> String? {
		take(fluent_errors_message(handle, index))
	}

	public var messages: [String] {
		(0..<count).compactMap { message(at: $0) }
	}
}

// MARK: - Bundles

/// The messages of one locale, ready to be formatted.
public final class FluentBundle {
	let handle: OpaquePointer

	/// `nil` when `locale` is not a language tag, or memory ran out.
	public init?(locale: String) {
		guard let handle = locale.withCString({ fluent_bundle_new($0) }) else {
			return nil
		}
		self.handle = handle
	}

	deinit { fluent_bundle_free(handle) }

	/// The locale this bundle speaks, canonicalized: "en-us" comes back as
	/// "en-US".
	public var locale: String { String(cString: fluent_bundle_locale(handle)) }

	/// Whether to wrap interpolations in Unicode isolation marks, so that a
	/// right-to-left name dropped into a left-to-right sentence does not drag
	/// the punctuation around it to the wrong end of the line.
	///
	/// On by default, which is right here: these strings are going into a
	/// window, and AppKit honours the marks. A command-line tool turns them
	/// off, because a terminal prints them.
	public func setUsesIsolating(_ on: Bool) {
		fluent_bundle_set_use_isolating(handle, on)
	}

	/// Parse `source` and add its messages and terms.
	///
	/// `Data` rather than `String` because that is what the API takes and
	/// what a file is: an entry that does not parse is reported and skipped,
	/// and the rest of the file is added regardless.
	@discardableResult
	public func add(resource source: Data, collecting errors: FluentErrors? = nil) -> Bool {
		source.withUnsafeBytes { raw in
			guard let base = raw.bindMemory(to: CChar.self).baseAddress else {
				return true // an empty resource adds nothing and fails at nothing
			}
			return fluent_bundle_add_resource(handle, base, raw.count, errors?.handle)
		}
	}

	public func hasMessage(_ id: String) -> Bool {
		id.withCString { fluent_bundle_has_message(handle, $0) }
	}

	/// Format a message, or `nil` when this bundle has no such message.
	///
	/// Missing is a value rather than an error because an application falling
	/// back through several translations simply asks the next one.
	public func format(
		_ id: String,
		args: FluentArgs? = nil,
		collecting errors: FluentErrors? = nil
	) -> String? {
		id.withCString { id in
			take(fluent_bundle_format(handle, id, args?.handle, errors?.handle))
		}
	}

	/// Format one attribute of a message, such as a `.tooltip`.
	public func format(
		_ id: String,
		attribute: String,
		args: FluentArgs? = nil,
		collecting errors: FluentErrors? = nil
	) -> String? {
		id.withCString { id in
			attribute.withCString { attribute in
				take(fluent_bundle_format_attribute(
					handle, id, attribute, args?.handle, errors?.handle))
			}
		}
	}

	/// Write numbers, money and dates the way the system's settings ask for,
	/// which macOS keeps apart from the display language. The message
	/// language is not touched, so plural rules stay those of the text.
	public func applySystemFormats() {
		var categories = fluent_categories()
		fluent_categories_current(&categories)
		fluent_bundle_apply_categories(handle, &categories)
	}
}
