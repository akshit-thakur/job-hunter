STATUSES = (
    "saved",
    "applied",
    "hr_screen",
    "tech_round",
    "final_round",
    "offer",
    "rejected",
    "withdrawn",
    "closed",
)

WORK_MODES = ("remote", "hybrid", "onsite", "freelance", "unknown")

SOURCES = (
    "linkedin",
    "company_site",
    "referral",
    "job_board",
    "recruiter",
    "naukri",
    "indeed",
    "company_portal",
    "upwork",
    "network",
    "other",
)

CLOSED_STATUSES = ("offer", "rejected", "withdrawn", "closed")

# Activities a user can record by hand.
APPLICATION_EVENT_TYPES = (
    "applied",
    "follow_up_sent",
    "reply_received",
    "interview_scheduled",
    "interview_completed",
    "referral_added",
    "offer_received",
    "rejected",
    "withdrawn",
    "note_added",
)

# Written by the app itself (same vocabulary as the macOS app). They are never
# offered for manual entry and POST /applications/{id}/events rejects them.
SYSTEM_EVENT_TYPES = (
    "created",
    "status_changed",
    "deactivated",
    "reactivated",
    "image_added",
    "image_deactivated",
    "image_reactivated",
)

# Display labels for app-written types; anything else (manual and legacy types
# such as resume_sent) falls back to title case.
EVENT_LABELS = {
    "created": "Created",
    "status_changed": "Status changed",
    "deactivated": "Deactivated",
    "reactivated": "Reactivated",
    "image_added": "Screenshot added",
    "image_deactivated": "Screenshot deactivated",
    "image_reactivated": "Screenshot reactivated",
}

# Screenshot types accepted on upload and on restore: content type and the
# file extensions that may carry it.
IMAGE_TYPES = {
    "image/jpeg": (".jpg", ".jpeg"),
    "image/png": (".png",),
    "image/gif": (".gif",),
    "image/webp": (".webp",),
}


def detect_image_type(content: bytes) -> str | None:
    """The image content type from the file's magic bytes, or None."""
    if content.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if content.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if content.startswith((b"GIF87a", b"GIF89a")):
        return "image/gif"
    if len(content) >= 12 and content[:4] == b"RIFF" and content[8:12] == b"WEBP":
        return "image/webp"
    return None


# Display names shared with the macOS app: words capitalised, with these
# exceptions.
DISPLAY_LABELS = {"hr_screen": "HR Screen", "linkedin": "LinkedIn"}


def display_label(value: object) -> str:
    """How a stored status, source, work mode or event type is shown ("hr_screen" -> "HR Screen")."""
    text = str(value or "")
    return DISPLAY_LABELS.get(text) or text.replace("_", " ").title()


APPLICATION_FIELDS = (
    "id",
    "company",
    "role_title",
    "location",
    "work_mode",
    "source",
    "jd_url",
    "salary_min",
    "salary_max",
    "status",
    "job_description",
    "applied_date",
    "notes",
    "created_at",
    "updated_at",
    "inactive_at",
)
