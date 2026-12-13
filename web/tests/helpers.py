from contextlib import closing

from app.db import get_connection
from app.queries import insert_application_image


def add_image_row(application_id: int, *, original_filename: str, stored_path: str, content_type: str, size_bytes: int) -> int:
    """Insert an application_images row (and its image_added event) for a file the test wrote."""
    with closing(get_connection()) as conn:
        image_id = insert_application_image(
            conn,
            application_id,
            original_filename=original_filename,
            stored_path=stored_path,
            content_type=content_type,
            size_bytes=size_bytes,
        )
        conn.commit()
        return image_id
