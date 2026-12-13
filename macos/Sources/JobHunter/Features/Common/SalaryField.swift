import SwiftUI

/// A number field that keeps what the user typed. Binding a `Double?` straight to text would rewrite
/// "12." to "12" mid-typing, so the text is held separately and parsed on every change.
struct SalaryField: View {
  let title: String
  @Binding var value: Double?
  @State private var text: String
  @State private var invalid = false

  init(_ title: String, value: Binding<Double?>) {
    self.title = title
    _value = value
    _text = State(initialValue: value.wrappedValue.map(formatNumber) ?? "")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      TextField(title, text: $text)
        .onChange(of: text) { _, new in apply(new) }
        .onChange(of: value) { _, new in
          if parse(text) != new { text = new.map(formatNumber) ?? "" }
        }
      if invalid {
        Text("Enter a number, for example 1200000.").font(.caption).foregroundStyle(.red)
      }
    }
  }

  private func parse(_ raw: String) -> Double? {
    let cleaned = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
    guard let number = Double(cleaned), number.isFinite else { return nil }
    return number
  }

  private func apply(_ raw: String) {
    if raw.trimmingCharacters(in: .whitespaces).isEmpty {
      invalid = false
      value = nil
    } else if let number = parse(raw) {
      invalid = false
      value = number
    } else {
      invalid = true  // keep the last good value; the field shows the problem
    }
  }
}
