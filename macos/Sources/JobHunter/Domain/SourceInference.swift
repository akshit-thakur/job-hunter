import Foundation

/// Infers an application source from a job-posting URL. Ported from the legacy `infer_source_from_url`:
/// hosts match exactly or as a subdomain, `www.` is ignored, and any other host means a company site.
public enum SourceInference {
  private static let groups: [(source: ApplicationSource, hosts: [String])] = [
    (.linkedin, ["linkedin.com"]),
    (.indeed, ["indeed.com"]),
    (.naukri, ["naukri.com"]),
    (
      .jobBoard,
      [
        "wellfound.com", "angel.co", "instahyre.com", "cutshort.io", "foundit.in", "monster.com",
        "dice.com", "hired.com",
      ]
    ),
    (
      .companyPortal,
      [
        "greenhouse.io", "lever.co", "ashbyhq.com", "workdayjobs.com", "myworkdayjobs.com",
        "icims.com", "smartrecruiters.com", "bamboohr.com", "workable.com", "jobvite.com",
        "successfactors.com", "oraclecloud.com", "taleo.net", "recruitee.com",
      ]
    ),
    // Added by the native app; the web app's table has it too.
    (.upwork, ["upwork.com"]),
  ]

  /// `nil` when there is no usable host (blank or malformed input).
  public static func source(from url: String?) -> ApplicationSource? {
    guard let text = url?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
      return nil
    }
    let candidate = text.contains("://") ? text : "https://\(text)"
    guard var host = URLComponents(string: candidate)?.host?.lowercased(), !host.isEmpty else {
      return nil
    }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    for group in groups {
      for pattern in group.hosts where host == pattern || host.hasSuffix(".\(pattern)") {
        return group.source
      }
    }
    return .companySite
  }
}
