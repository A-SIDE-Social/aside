# Account deletion policy

A/SIDE distinguishes reversible deactivation from permanent deletion.

- Deactivation sets `users.deleted_at` and can be restored by an operator.
- Permanent deletion removes the `users` row through `permanentlyDeleteUser`.
  The app and the confirmed admin-dashboard action use this path.

## Deleting your own account

In Settings, choose **Delete Account**. The app emails a six-digit code to the
sign-in address, and `DELETE /v1/users/me` needs that code and the current
refresh token. An access token alone deletes nothing. The code is used up in
the same transaction as the deletion, then the address gets a confirmation.
The app also clears messaging keys and cached data from the device.

Deleting an account doesn't cancel an App Store or Google Play subscription.
The app and the confirmation email say so. Accounts listed in `ADMIN_USER_IDS` can't
delete themselves, and accounts without an email address have to contact
support.

## Relational policy

Migration `027_user_deletion_policy.sql` gives every direct foreign key to
`users` an explicit action. The integration suite queries PostgreSQL's catalog
and fails if a future relationship falls back to `NO ACTION`.

Private or dependent records use `ON DELETE CASCADE`, including invites owned
by the user, follows, posts and media metadata, lists, memberships, comments,
stories, direct conversations, conversation membership, messages authored by
the user, notifications addressed to the user, sessions, device/contact data,
preferences, subscriptions, and encryption keys.

Shared operational records use `ON DELETE SET NULL`, including an invite's
historical redeemer, a surviving group conversation's creator, notification
actors, admin-audit actors/targets, and broadcast initiators. Audit details for
the deleted target are cleared because they may contain an old email address.

Group conversations are the only domain-specific handoff. The deletion service
promotes the oldest remaining member in the same transaction. A group with no
remaining member is dissolved. Direct conversations are deleted when either
participant is deleted.

## Object storage

A `BEFORE DELETE` database trigger copies attributable object keys into
`media_deletion_queue` before relational cascades remove their source rows.
The API processes this outbox after commit and retries at startup and hourly.
Temporary object-storage failures therefore cannot partially restore the
database deletion or silently lose the cleanup work.

Since migration 033, `media_objects` stores the uploader of each file. The
worker skips files that are still referenced elsewhere. Files uploaded before
033 have no uploader on record and are held for 30 days (`not_before`) after
the account is deleted. Post deletion uses the same queue.

Encrypted DM attachment uploads are recorded in `dm_attachment_objects` from
migration 027 onward. Older encrypted attachment blobs were deliberately opaque
and were not associated with an uploader in the database, so they cannot be
retroactively attributed. Bucket lifecycle/retention policy remains the safety
net for those pre-migration objects.

## Operational use

Use the admin dashboard's **Permanently delete account** action for support
requests. It requires the operator to type `DELETE`, rejects self-deletion, and
uses the same transactional service as the app. Direct SQL deletion is
foreign-key safe and queues media, but it cannot perform group-admin handoff;
it should be reserved for recovery work.
