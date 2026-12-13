import SwiftUI

/// The editable fields shared by the new-application sheet and the detail view's edit mode.
struct ApplicationFormFields: View {
  @Binding var application: Application

  var body: some View {
    TextField("Company", text: $application.company)
    TextField("Role", text: $application.roleTitle)
    TextField("Location", text: optionalText($application.location))
    TextField("Job URL", text: optionalText($application.jdURL))
    TextField("Applied date (YYYY-MM-DD)", text: optionalText($application.appliedDate))
    Picker("Status", selection: $application.status) {
      ForEach(ApplicationStatus.allCases, id: \.self) { Text($0.label).tag($0) }
    }
    Picker("Source", selection: $application.source) {
      ForEach(ApplicationSource.allCases, id: \.self) { Text($0.label).tag($0) }
    }
    Picker("Work mode", selection: $application.workMode) {
      ForEach(WorkMode.allCases, id: \.self) { Text($0.label).tag($0) }
    }
    SalaryField("Salary minimum", value: $application.salaryMin)
    SalaryField("Salary maximum", value: $application.salaryMax)
    TextField("Job description", text: optionalText($application.jobDescription), axis: .vertical)
      .lineLimit(3...10)
    TextField("Notes", text: optionalText($application.notes), axis: .vertical).lineLimit(2...8)
  }
}
