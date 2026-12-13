import Foundation

/// The single owner of the native SQLite store (SRS DB-05). Every method runs to completion on the
/// actor without suspending, so a transaction can never interleave with another caller's writes.
public actor AppDatabase {
  public let path: URL
  private let store: SQLiteDatabase

  private static let applicationColumns =
    "id,company,role_title,location,work_mode,source,jd_url,salary_min,salary_max,status,"
    + "job_description,applied_date,notes,created_at,updated_at,inactive_at,revision"

  /// Newest first by the instant, not the text: stamps carry the local offset at the time they were
  /// written, so text order breaks across a daylight-saving or time-zone change. Text that is not a
  /// timestamp sorts after real ones.
  private static let byUpdated = "datetime(updated_at) DESC, updated_at DESC, id DESC"

  public init(path: URL) throws {
    self.path = path
    try FileManager.default.createDirectory(
      at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    let store = try SQLiteDatabase(path: path)
    try Schema.prepare(store)
    self.store = store
  }

  // MARK: - Applications

  /// Creates the application and its attachments in one transaction. Each attachment must already be
  /// validated and staged; its `applicationID` is replaced by the new application's id. With
  /// `rejectingDuplicate`, an active application with the same company and role fails the create with
  /// `DuplicateApplication`; checking inside the same actor call makes it safe against a concurrent save.
  public func create(
    _ input: Application, attachments: [ApplicationImage] = [], rejectingDuplicate: Bool = false
  ) throws -> Application {
    try validate(input)
    if rejectingDuplicate,
      let existing = try duplicateCandidate(company: input.company, roleTitle: input.roleTitle)
    {
      throw DuplicateApplication(existing: existing)
    }
    return try store.transaction {
      let now = Timestamp.now()
      try store.run(
        """
        INSERT INTO applications(company,role_title,location,work_mode,source,jd_url,salary_min,
          salary_max,status,job_description,applied_date,notes,created_at,updated_at,inactive_at)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """,
        [
          input.company, input.roleTitle, input.location, input.workMode.rawValue,
          input.source.rawValue, input.jdURL, input.salaryMin, input.salaryMax,
          input.status.rawValue, input.jobDescription, input.appliedDate, input.notes, now, now,
          input.inactiveAt,
        ])
      let id = store.lastInsertRowID
      // Like the legacy app, the first event says how the application started and when.
      try insertEvent(
        applicationID: id, type: Self.initialEventType(input.status), note: input.notes,
        at: input.appliedDate ?? now)
      // An imported row can arrive already inactive; say so in its history, as `setInactive` would.
      if let inactiveAt = input.inactiveAt {
        try insertEvent(applicationID: id, type: "deactivated", note: nil, at: inactiveAt)
      }
      for attachment in attachments { try insertImage(attachment, applicationID: id) }
      guard let saved = try fetch(id) else {
        throw DatabaseError.notFound("Application \(id) not found")
      }
      return saved
    }
  }

  /// Saves edited fields. Fails with `staleEdit` if the stored revision differs from `input.revision`.
  /// Inactivity is not editable here; use `setInactive` so it is always recorded in the history.
  @discardableResult
  public func update(_ input: Application) throws -> Application {
    guard let id = input.id else { throw DatabaseError.query("Missing application ID") }
    return try store.transaction {
      guard let current = try fetch(id) else {
        throw DatabaseError.notFound("Application \(id) not found")
      }
      guard current.revision == input.revision else { throw DatabaseError.staleEdit }
      try validate(input, keepingDate: current.appliedDate)
      let now = Timestamp.now()
      // Unrecognised legacy text survives an edit unless the user chose a different value.
      let raw =
        try store.rows("SELECT status,source,work_mode FROM applications WHERE id=?", [id])
        .first?.values ?? []
      func kept(_ column: String, _ index: Int, unchanged: Bool, _ new: String) -> Any? {
        unchanged && current.unrecognized[column] != nil && index < raw.count ? raw[index] : new
      }
      let status = kept(
        "status", 0, unchanged: current.status == input.status, input.status.rawValue)
      let source = kept(
        "source", 1, unchanged: current.source == input.source, input.source.rawValue)
      let workMode = kept(
        "work_mode", 2, unchanged: current.workMode == input.workMode, input.workMode.rawValue)
      var input = input
      if current.status != input.status, Self.countsAsApplied(input.status),
        (input.appliedDate ?? "").trimmingCharacters(in: .whitespaces).isEmpty
      {
        input.appliedDate = Self.today()
      }
      try store.run(
        """
        UPDATE applications SET company=?,role_title=?,location=?,work_mode=?,source=?,jd_url=?,
          salary_min=?,salary_max=?,status=?,job_description=?,applied_date=?,notes=?,
          updated_at=?,revision=revision+1 WHERE id=? AND revision=?
        """,
        [
          input.company, input.roleTitle, input.location, workMode, source, input.jdURL,
          input.salaryMin, input.salaryMax, status, input.jobDescription, input.appliedDate,
          input.notes, now, id, input.revision,
        ])
      if current.status != input.status {
        try insertStatusChange(
          id, from: raw.first.flatMap { $0 as? String }, to: input.status, at: now)
      }
      if let notes = input.notes, !notes.isEmpty, notes != current.notes {
        try insertEvent(applicationID: id, type: "note_added", note: notes, at: now)
      }
      return try fetch(id)!
    }
  }

  @discardableResult
  public func setStatus(id: Int64, status: ApplicationStatus) throws -> Application {
    try store.transaction {
      guard let current = try fetch(id) else {
        throw DatabaseError.notFound("Application \(id) not found")
      }
      if current.status == status { return current }
      let now = Timestamp.now()
      let previous = try store.rows("SELECT status FROM applications WHERE id=?", [id])
        .first?.string(0)
      try store.run(
        "UPDATE applications SET status=?,updated_at=?,revision=revision+1 WHERE id=?",
        [status.rawValue, now, id])
      try fillAppliedDateIfBlank(id, newStatus: status)
      try insertStatusChange(id, from: previous, to: status, at: now)
      return try fetch(id)!
    }
  }

  /// Idempotent: repeating a request that matches the current state changes nothing and logs nothing.
  @discardableResult
  public func setInactive(id: Int64, inactive: Bool) throws -> Application {
    try store.transaction {
      guard let current = try fetch(id) else {
        throw DatabaseError.notFound("Application \(id) not found")
      }
      if (current.inactiveAt != nil) == inactive { return current }
      let now = Timestamp.now()
      try store.run(
        "UPDATE applications SET inactive_at=?,updated_at=?,revision=revision+1 WHERE id=?",
        [inactive ? now : nil, now, id])
      try insertEvent(
        applicationID: id, type: inactive ? "deactivated" : "reactivated", note: nil, at: now)
      return try fetch(id)!
    }
  }

  /// Applies the given fields to every id, or to none: all ids are checked before anything is written.
  public func bulkUpdate(
    ids: [Int64], status: ApplicationStatus? = nil, source: ApplicationSource? = nil,
    workMode: WorkMode? = nil
  ) throws {
    var assignments: [String] = []
    var values: [Any?] = []
    if let status {
      assignments.append("status=?")
      values.append(status.rawValue)
    }
    if let source {
      assignments.append("source=?")
      values.append(source.rawValue)
    }
    if let workMode {
      assignments.append("work_mode=?")
      values.append(workMode.rawValue)
    }
    let unique = Array(Set(ids))
    guard !unique.isEmpty, !assignments.isEmpty else { return }
    try store.transaction {
      let placeholders = unique.map { _ in "?" }.joined(separator: ",")
      let found = try store.rows(
        "SELECT id,status,source,work_mode FROM applications WHERE id IN (\(placeholders))", unique)
      guard found.count == unique.count else {
        let missing = Set(unique).subtracting(found.compactMap { $0.int64(0) })
        throw DatabaseError.notFound(
          "Application \(missing.sorted().map(String.init).joined(separator: ", ")) not found")
      }
      let now = Timestamp.now()
      for row in found {
        guard let id = row.int64(0) else { continue }
        // A row that already holds every chosen value keeps its `updated_at` and revision, as on the web.
        if status.map({ row.string(1) == $0.rawValue }) ?? true,
          source.map({ row.string(2) == $0.rawValue }) ?? true,
          workMode.map({ row.string(3) == $0.rawValue }) ?? true
        {
          continue
        }
        try store.run(
          "UPDATE applications SET \(assignments.joined(separator: ",")),updated_at=?,"
            + "revision=revision+1 WHERE id=?",
          values + [now, id])
        if let status, row.string(1) != status.rawValue {
          try fillAppliedDateIfBlank(id, newStatus: status)
          try insertStatusChange(id, from: row.string(1), to: status, at: now)
        }
      }
    }
  }

  public func application(id: Int64) throws -> Application? { try fetch(id) }

  /// A status past "saved" means the application went out, so it counts toward the weekly target only
  /// with an applied date. Changing to such a status fills a blank date with today; a date already
  /// there is never changed. The web app follows the same rule.
  static func countsAsApplied(_ status: ApplicationStatus) -> Bool { status != .saved }

  static func today() -> String { IndiaTime.today() }

  private func fillAppliedDateIfBlank(_ id: Int64, newStatus: ApplicationStatus) throws {
    guard Self.countsAsApplied(newStatus) else { return }
    try store.run(
      "UPDATE applications SET applied_date=? WHERE id=? AND COALESCE(TRIM(applied_date),'')=''",
      [Self.today(), id])
  }

  /// The first active application with the same company and role, ignoring case and surrounding
  /// spaces. Used to warn before creating a likely duplicate; inactive applications are not counted.
  public func duplicateCandidate(company: String, roleTitle: String) throws -> Application? {
    let company = company.trimmingCharacters(in: .whitespacesAndNewlines)
    let role = roleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !company.isEmpty, !role.isEmpty else { return nil }
    return try store.rows(
      """
      SELECT \(Self.applicationColumns) FROM applications
      WHERE inactive_at IS NULL AND LOWER(TRIM(company))=LOWER(?) AND LOWER(TRIM(role_title))=LOWER(?)
      ORDER BY id LIMIT 1
      """, [company, role]
    ).first.map(Self.makeApplication)
  }

  public func list(_ filter: ApplicationFilter = .init()) throws -> [Application] {
    var sql = "SELECT \(Self.applicationColumns) FROM applications WHERE 1=1"
    var args: [Any?] = []
    switch filter.visibility {
    case .active: sql += " AND inactive_at IS NULL"
    case .inactive: sql += " AND inactive_at IS NOT NULL"
    case .all: break
    }
    if !filter.search.isEmpty {
      sql +=
        " AND (company LIKE ? ESCAPE '\\' OR role_title LIKE ? ESCAPE '\\' OR location LIKE ? ESCAPE '\\')"
      let pattern = "%\(Self.escapeLike(filter.search))%"
      args += [pattern, pattern, pattern]
    }
    if let status = filter.status {
      sql += " AND status=?"
      args.append(status.rawValue)
    }
    if let source = filter.source {
      sql += " AND source=?"
      args.append(source.rawValue)
    }
    if let workMode = filter.workMode {
      sql += " AND work_mode=?"
      args.append(workMode.rawValue)
    }
    // The same orders as the web app. SQLite sorts NULL below every value, so applications without an
    // applied date come last under DESC.
    switch filter.sort {
    case .appliedStatusUpdated:
      // `updated_at ASC` is deliberate: it is the web app's default order, oldest edit first within
      // the same date and status.
      sql +=
        " ORDER BY applied_date DESC, status COLLATE NOCASE ASC, updated_at ASC, id DESC"
    case .recentlyUpdated: sql += " ORDER BY \(Self.byUpdated)"
    case .appliedDate: sql += " ORDER BY applied_date DESC, updated_at DESC, id DESC"
    case .company:
      sql += " ORDER BY company COLLATE NOCASE ASC, role_title COLLATE NOCASE ASC, id DESC"
    case .status: sql += " ORDER BY status COLLATE NOCASE ASC, updated_at DESC, id DESC"
    case .location:
      sql += " ORDER BY location COLLATE NOCASE ASC, company COLLATE NOCASE ASC, id DESC"
    }
    return try store.rows(sql, args).map(Self.makeApplication)
  }

  /// An unsaved copy for the "Duplicate" action. Company and URL are cleared; nothing is persisted.
  public func duplicateDraft(id: Int64) throws -> Application {
    guard var copy = try fetch(id) else { throw DatabaseError.notFound("Application not found") }
    copy.id = nil
    copy.company = ""
    copy.jdURL = nil
    copy.createdAt = nil
    copy.updatedAt = nil
    copy.inactiveAt = nil
    copy.revision = 0
    return copy
  }

  /// True when there are no applications at all, inactive ones included.
  public func isEmpty() throws -> Bool {
    try store.rows("SELECT EXISTS(SELECT 1 FROM applications)").first?.int64(0) == 0
  }

  public func count() throws -> Int {
    Int(
      try store.rows("SELECT COUNT(*) FROM applications WHERE inactive_at IS NULL").first?
        .int64(0) ?? 0)
  }

  // MARK: - Activity

  /// Newest first, matching the legacy timeline order.
  public func events(for id: Int64) throws -> [ApplicationEvent] {
    try store.rows(
      """
      SELECT id,application_id,event_type,occurred_at,note,metadata_json,created_at
      FROM application_events WHERE application_id=? ORDER BY occurred_at DESC, id DESC
      """, [id]
    ).map {
      ApplicationEvent(
        id: $0.int64(0) ?? 0, applicationID: $0.int64(1) ?? 0, eventType: $0.string(2) ?? "",
        occurredAt: $0.string(3) ?? "", note: $0.string(4), metadataJSON: $0.string(5),
        createdAt: $0.string(6) ?? "")
    }
  }

  public func addEvent(applicationID: Int64, type: String, note: String?) throws {
    try insertEvent(applicationID: applicationID, type: type, note: note, at: Timestamp.now())
  }

  // MARK: - Attachments

  /// Stores the metadata row and its `image_added` event together.
  @discardableResult
  public func addImage(_ image: ApplicationImage) throws -> ApplicationImage {
    try store.transaction {
      let saved = try insertImage(image, applicationID: image.applicationID)
      try touch(image.applicationID)
      return saved
    }
  }

  public func images(for id: Int64) throws -> [ApplicationImage] {
    try store.rows(
      """
      SELECT id,application_id,stored_path,original_filename,content_type,size_bytes,caption,
        sha256,created_at,inactive_at
      FROM application_images WHERE application_id=? ORDER BY created_at, id
      """, [id]
    ).map {
      ApplicationImage(
        id: $0.int64(0) ?? 0, applicationID: $0.int64(1) ?? 0, storedPath: $0.string(2) ?? "",
        originalFilename: $0.string(3) ?? "", contentType: $0.string(4) ?? "",
        sizeBytes: Int($0.int64(5) ?? 0), caption: $0.string(6), sha256: $0.string(7),
        createdAt: $0.string(8) ?? "", inactiveAt: $0.string(9))
    }
  }

  /// Every `stored_path` in the store, for startup recovery.
  public func storedImagePaths() throws -> Set<String> {
    Set(try store.rows("SELECT stored_path FROM application_images").compactMap { $0.string(0) })
  }

  /// Idempotent: a request that matches the current state changes nothing and logs nothing. Otherwise
  /// the change and its `image_deactivated` / `image_reactivated` event commit together. Attachment
  /// inactivity is independent of the parent application (FR-07).
  public func setImageInactive(id: Int64, inactive: Bool) throws {
    try store.transaction {
      guard
        let row = try store.rows(
          "SELECT application_id,original_filename,inactive_at FROM application_images WHERE id=?",
          [id]
        ).first, let applicationID = row.int64(0)
      else { throw DatabaseError.notFound("Screenshot \(id) not found") }
      if (row.string(2) != nil) == inactive { return }
      let now = Timestamp.now()
      try store.run(
        "UPDATE application_images SET inactive_at=? WHERE id=?", [inactive ? now : nil, id])
      try insertEvent(
        applicationID: applicationID, type: inactive ? "image_deactivated" : "image_reactivated",
        note: row.string(1), metadata: ["image_id": id], at: now)
      try touch(applicationID)
    }
  }

  // MARK: - Reporting

  /// Legacy parity: see `DashboardMetrics`. `today` and `calendar` are parameters so tests can fix them.
  public func dashboardMetrics(today: Date = Date(), calendar: Calendar = .mondayFirst) throws
    -> DashboardMetrics
  {
    let week = calendar.dateInterval(of: .weekOfYear, for: today)
    let start = week?.start ?? today
    let end = calendar.date(byAdding: .day, value: 6, to: start) ?? start
    // Built from the calendar's own fields, so a calendar in any time zone yields consistent day strings.
    func day(_ date: Date) -> String {
      let parts = calendar.dateComponents([.year, .month, .day], from: date)
      return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
    let weekStart = day(start)
    let weekEnd = day(end)

    let counted = "inactive_at IS NULL AND COALESCE(work_mode,'') != 'freelance'"
    var metrics = DashboardMetrics()
    metrics.weekStart = weekStart
    metrics.weekEnd = weekEnd
    metrics.weeklyTarget = try weeklyTarget()
    if let row = try store.rows(
      """
      SELECT COUNT(*),
        COALESCE(SUM(CASE WHEN applied_date BETWEEN ? AND ? THEN 1 ELSE 0 END),0),
        COALESCE(SUM(CASE WHEN status NOT IN ('offer','rejected','withdrawn','closed') THEN 1 ELSE 0 END),0),
        COALESCE(SUM(CASE WHEN status='rejected' THEN 1 ELSE 0 END),0),
        COALESCE(SUM(CASE WHEN status='closed' THEN 1 ELSE 0 END),0),
        COALESCE(SUM(CASE WHEN status IN ('hr_screen','tech_round','final_round') THEN 1 ELSE 0 END),0),
        COALESCE(SUM(CASE WHEN status != 'saved' THEN 1 ELSE 0 END),0)
      FROM applications WHERE \(counted)
      """, [weekStart, weekEnd]
    ).first {
      func value(_ index: Int) -> Int { Int(row.int64(index) ?? 0) }
      metrics.total = value(0)
      metrics.weeklySubmitted = value(1)
      metrics.active = value(2)
      metrics.rejected = value(3)
      metrics.closed = value(4)
      metrics.interviewing = value(5)
      metrics.applied = value(6)
    }
    metrics.statusBreakdown = try breakdown("status", where: counted)
    metrics.sourceBreakdown = try breakdown("source", where: counted)
    metrics.workModeBreakdown = try breakdown("work_mode", where: counted)
    metrics.locationBreakdown = try breakdown("location", where: counted)
    metrics.recent = try recentApplications(limit: 10)
    return metrics
  }

  /// Most recently updated applications that are still open. Unlike the totals, freelance is included,
  /// matching the legacy "latest applications" query.
  public func recentApplications(limit: Int = 10) throws -> [Application] {
    try store.rows(
      """
      SELECT \(Self.applicationColumns) FROM applications
      WHERE inactive_at IS NULL AND status NOT IN ('offer','rejected','withdrawn','closed')
      ORDER BY \(Self.byUpdated) LIMIT ?
      """, [max(1, min(limit, 50))]
    ).map(Self.makeApplication)
  }

  public func latestApplication() throws -> Application? {
    try store.rows(
      "SELECT \(Self.applicationColumns) FROM applications WHERE inactive_at IS NULL ORDER BY \(Self.byUpdated) LIMIT 1"
    ).first.map(Self.makeApplication)
  }

  public static let defaultWeeklyTarget = 25

  public func weeklyTarget() throws -> Int {
    let stored = try store.rows("SELECT value FROM app_metadata WHERE key='weekly_target'")
      .first?.string(0).flatMap { Int($0) }
    return stored.map { max($0, 1) } ?? Self.defaultWeeklyTarget
  }

  public func setWeeklyTarget(_ target: Int) throws {
    guard (1...1000).contains(target) else {
      throw DatabaseError.query("The weekly target must be between 1 and 1000.")
    }
    try store.run(
      """
      INSERT INTO app_metadata(key,value,updated_at) VALUES('weekly_target',?,?)
      ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at
      """, [String(target), Timestamp.now()])
  }

  private func breakdown(_ column: String, where condition: String) throws -> [CountRow] {
    precondition(["status", "source", "work_mode", "location"].contains(column))
    return try store.rows(
      """
      SELECT \(column), COUNT(*) FROM applications
      WHERE \(condition) AND NULLIF(\(column),'') IS NOT NULL AND LOWER(\(column)) != 'unknown'
      GROUP BY \(column) ORDER BY COUNT(*) DESC, \(column)
      """
    ).compactMap { row in
      row.string(0).map { CountRow(label: $0, count: Int(row.int64(1) ?? 0)) }
    }
  }

  // MARK: - Maintenance

  /// Folds the write-ahead log into the main file so the file alone holds every committed row.
  /// Call before moving or replacing the database file.
  public func checkpoint() throws {
    try store.exec("PRAGMA wal_checkpoint(TRUNCATE)")
  }

  /// Checkpoints and closes the connection, for a caller about to move the store's files. Never
  /// throws: a checkpoint that fails leaves the log beside the file, and SQLite replays it on the next
  /// open. Every later call throws `DatabaseError.closed`.
  public func close() {
    try? checkpoint()
    store.close()
  }

  // MARK: - Import

  /// Applies an approved import as one transaction and records it in `import_operations`.
  /// Any failure, including a record that changed since the preview, rolls back every row.
  /// Reusing a `token` fails with `duplicateImport`, which makes accidental double-commits harmless.
  public func commitImport(
    _ changes: [ImportChange], skipped: Int, errors: Int = 0, token: String
  ) throws -> ImportReport {
    try store.transaction {
      let existing = try store.rows(
        "SELECT 1 FROM import_operations WHERE token=?", [token])
      guard existing.isEmpty else { throw DatabaseError.duplicateImport }
      var report = ImportReport(skipped: skipped, errors: errors)
      for change in changes {
        if change.isNew {
          _ = try create(change.application)
          report.created += 1
        } else {
          try update(change.application)
          report.updated += 1
        }
      }
      let now = Timestamp.now()
      let json = String(data: try JSONEncoder().encode(report), encoding: .utf8)
      try store.run(
        """
        INSERT INTO import_operations(token,status,return_to,result_json,created_at,completed_at)
        VALUES(?,?,?,?,?,?)
        """, [token, "completed", "", json, now, now])
      return report
    }
  }

  // MARK: - Internals

  /// A screenshot change counts as activity for "Recently updated" but is not an edit of the
  /// application's fields, so the revision (the stale-edit check) stays put, as on the web.
  private func touch(_ id: Int64) throws {
    try store.run("UPDATE applications SET updated_at=? WHERE id=?", [Timestamp.now(), id])
  }

  private func fetch(_ id: Int64) throws -> Application? {
    try store.rows("SELECT \(Self.applicationColumns) FROM applications WHERE id=?", [id])
      .first.map(Self.makeApplication)
  }

  @discardableResult
  private func insertImage(_ image: ApplicationImage, applicationID: Int64) throws
    -> ApplicationImage
  {
    try store.run(
      """
      INSERT INTO application_images(application_id,original_filename,stored_path,content_type,
        size_bytes,caption,created_at,inactive_at,sha256) VALUES(?,?,?,?,?,?,?,?,?)
      """,
      [
        applicationID, image.originalFilename, image.storedPath, image.contentType,
        image.sizeBytes, image.caption, image.createdAt, image.inactiveAt, image.sha256,
      ])
    let id = store.lastInsertRowID
    try insertEvent(
      applicationID: applicationID, type: "image_added", note: image.originalFilename,
      metadata: ["image_id": id], at: Timestamp.now())
    return ApplicationImage(
      id: id, applicationID: applicationID, storedPath: image.storedPath,
      originalFilename: image.originalFilename, contentType: image.contentType,
      sizeBytes: image.sizeBytes, caption: image.caption, sha256: image.sha256,
      createdAt: image.createdAt, inactiveAt: image.inactiveAt)
  }

  private func insertEvent(
    applicationID: Int64, type: String, note: String?, metadata: [String: Any]? = nil,
    at time: String
  ) throws {
    let json = try metadata.map {
      String(
        decoding: try JSONSerialization.data(withJSONObject: $0, options: .sortedKeys),
        as: UTF8.self)
    }
    try store.run(
      """
      INSERT INTO application_events(application_id,event_type,occurred_at,note,metadata_json,
        created_at) VALUES(?,?,?,?,?,?)
      """, [applicationID, type, time, note, json, Timestamp.now()])
  }

  /// Same shape as the legacy `_log_application_changes`, so both apps read each other's history.
  private func insertStatusChange(
    _ id: Int64, from old: String?, to new: ApplicationStatus, at time: String
  ) throws {
    try insertEvent(
      applicationID: id, type: Self.statusEventType(new), note: nil,
      metadata: ["from_status": old ?? NSNull(), "to_status": new.rawValue], at: time)
  }

  static func initialEventType(_ status: ApplicationStatus) -> String {
    switch status {
    case .applied: "applied"
    case .rejected: "rejected"
    case .withdrawn: "withdrawn"
    case .offer: "offer_received"
    default: "created"
    }
  }

  static func statusEventType(_ status: ApplicationStatus) -> String {
    switch status {
    case .rejected: "rejected"
    case .withdrawn: "withdrawn"
    case .offer: "offer_received"
    default: "status_changed"
    }
  }

  private static func escapeLike(_ text: String) -> String {
    text.replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "%", with: "\\%")
      .replacingOccurrences(of: "_", with: "\\_")
  }

  private static func makeApplication(_ row: Row) -> Application {
    var unrecognized: [String: String] = [:]
    func parse<T: RawRepresentable>(_ index: Int, _ column: String, fallback: T) -> T
    where T.RawValue == String {
      let text = row.string(index)
      if let text, let value = T(rawValue: text) { return value }
      unrecognized[column] = text.map { $0.isEmpty ? "(blank)" : $0 } ?? "(empty)"
      return fallback
    }
    var application = Application(
      id: row.int64(0), company: row.string(1) ?? "", roleTitle: row.string(2) ?? "",
      location: row.string(3), workMode: parse(4, "work_mode", fallback: WorkMode.unknown),
      source: parse(5, "source", fallback: ApplicationSource.other), jdURL: row.string(6),
      salaryMin: row.double(7), salaryMax: row.double(8),
      status: parse(9, "status", fallback: ApplicationStatus.saved),
      jobDescription: row.string(10), appliedDate: row.string(11), notes: row.string(12),
      createdAt: row.string(13), updatedAt: row.string(14), inactiveAt: row.string(15),
      revision: Int(row.int64(16) ?? 0))
    application.unrecognized = unrecognized
    return application
  }
}
