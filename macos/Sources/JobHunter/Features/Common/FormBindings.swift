import SwiftUI

/// Bridges an optional string model field to a non-optional text field binding.
func optionalText(_ b: Binding<String?>) -> Binding<String> {
  Binding(get: { b.wrappedValue ?? "" }, set: { b.wrappedValue = $0.nilIfEmpty })
}

extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}
