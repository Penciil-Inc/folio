# MarkUs API coverage for Penciil Folio

Phase 1 deliverable. What the upstream MarkUs REST API covers, what it does not,
and which gaps block which part of the Folio plan.

Surveyed against `master` @ `f6dd8b49c` (upstream commit "Ensured API-created
courses can use autotest.default_url", #8222). Re-check after each upstream sync
that changes `app/controllers/api/` or `config/routes.rb`.

Upstream reference: [`docs/docs/technical-guides/restful-api.md`](../docs/docs/technical-guides/restful-api.md).
Routes: [`config/routes.rb`](../config/routes.rb) `namespace :api` (line 571).

---

## 1. Authentication and authorization

### API authentication

A static per-user token in an HTTP header:

```
Authorization: MarkUsAuth <api_key>
```

`Api::MainApiController#authenticate` does `User.find_by(api_key: <token>)`
([`app/controllers/api/main_api_controller.rb:37`](../app/controllers/api/main_api_controller.rb#L37)).
Notes that matter for us:

- **The stored column is the bearer token.** `User#reset_api_key` writes
  `Digest::SHA256.base64digest(key)` into `users.api_key` and that value is what
  the client sends. It is not a hash of a separately-issued secret, so the
  `users.api_key` column is credential material at rest — treat the Folio
  database as holding live secrets.
- **No expiry.** Upstream has a `TODO` about rotation
  ([`app/models/user.rb:144`](../app/models/user.rb#L144)). Keys only change via
  the user's settings page or `rake markus:reset_api_key` (which resets *every*
  key).
- **Remote auth does not apply to the API.** Upstream says so explicitly:
  "remote authentication is not supported. API key must be used." The
  `X-Forwarded-User` mechanism is browser-session only.

### Who may call what

`Api::MainApiPolicy` ([`app/policies/api/main_api_policy.rb`](../app/policies/api/main_api_policy.rb)):

```ruby
default_rule :manage?
pre_check :admin_user?          # AdminUser ⇒ allow everything
def manage? = role&.instructor? # otherwise: course instructor only
```

So there are effectively two callers:

| Caller | Can do |
| --- | --- |
| `AdminUser` | Everything, all courses. Required for users and courses. |
| Course `Instructor` | Everything within that course, except users and courses. |
| `Student` role | Only `POST /api/assignments/:id/submit_file`. |
| `Ta` role | Nothing (`manage?` is instructor-only). |

Two policies narrow this further:

- `Api::UserPolicy#manage?` is hard-coded `false` → **only an `AdminUser` can
  list, create or update users**.
- `Api::CoursePolicy` aliases `create?`/`update?` to `admin_user?` → **only an
  `AdminUser` can create or update courses**.

**Consequence for the integration:** Penciil needs exactly one service
`AdminUser` in Folio and holds its API key. Per-course instructor keys cannot
provision users or courses, so they do not remove that need.

**Bootstrap gap:** there is no API to mint an API key — `reset_api_key?` is a
user acting on themselves through the web UI. The service account's first key
has to be created out of band:

```bash
docker compose exec rails bundle exec rails runner \
  'u = AdminUser.find_or_create_by!(user_name: "penciil-svc", first_name: "Penciil", last_name: "Service"); u.reset_api_key; puts u.api_key'
```

This belongs in the Phase 2 deploy runbook, not in application code.

### Browser login (the plan's open question)

**Which external auth mode will Penciil use with MarkUs?** MarkUs supports two.
For Penciil-as-the-only-login, the answer is **remote auth via a trusted
proxy header**, not LTI.

How remote auth works ([`app/lib/session_handler.rb`](../app/lib/session_handler.rb),
[`app/controllers/main_controller.rb`](../app/controllers/main_controller.rb)):

1. Set `remote_auth_login_url` in settings. The login page then renders a
   "Log in with <`remote_auth_login_name`>" link
   ([`app/views/main/login.html.erb:65`](../app/views/main/login.html.erb#L65)).
2. That link hits `GET /main/login_remote_auth`, which sets
   `session[:auth_type] = 'remote'` and redirects to Penciil.
3. Penciil authenticates, then sends the user back to Folio **through a reverse
   proxy that sets the `X-Forwarded-User` header** to the Penciil username.
4. `SessionHandler#real_user` reads `request.env['HTTP_X_FORWARDED_USER']` and
   does `User.find_by(user_name: ...)`. If no such user exists, login fails with
   `main.external_authentication_user_not_found`.
5. Optionally `remote_validate_file` runs a script per request for extra checks
   (upstream uses it for IP validation).

Three things follow:

- **The user must already exist in Folio.** Remote auth never creates users. So
  Penciil must push the user via `POST /api/users` *before* first sign-in, or
  on the fly during the redirect. Usernames must match exactly between Penciil
  and Folio, which makes the Penciil username the join key.
- **The join key must match `/\A[a-zA-Z0-9\-_]+\z/`.** `User` validates
  `user_name` against that regex for everyone except autotest and admin users
  ([`app/models/user.rb:55`](../app/models/user.rb#L55)): letters, digits,
  hyphen and underscore only — **no dots, no `@`**. An email address therefore
  cannot be the join key. Verified against a running instance:
  `POST /api/users` with `penciil.test.student1` is rejected
  `422 "User Name must be alphanumeric, hyphen, or underscore characters"`,
  while `penciil_test_student1` returns `201`. Penciil needs a sanitised,
  stable username to push — and because it is the join key, it must never
  change for a given person.
- **`X-Forwarded-User` is trusted unconditionally.** Anyone who can reach Rails
  directly with that header becomes any user. The proxy **must strip a
  client-supplied `X-Forwarded-User`** before setting its own, and Rails must
  not be reachable except through the proxy. This is the single highest-risk
  item in the integration; it belongs in the risk table.
- **Sessions do not time out under remote auth.** `session_expired?` returns
  `remote_user_name.nil?` and `session_time_remaining` returns `0`
  ([`session_handler.rb:145`](../app/lib/session_handler.rb#L145)). Session
  lifetime becomes entirely Penciil's responsibility.

These keys are **not** in `config/settings.yml` — they appear only in
`config/settings/development.yml` and `test.yml`. In production they go into the
`settings.local.yml` secret that `compose-prod.yaml` mounts.

LTI 1.3 also exists (`lti_deployment`, `lti_client`, roster and grade sync) but
it is for Folio-inside-Canvas/Moodle, which is the opposite direction from what
we want. Not used in phases 1–5.

---

## 2. What the API covers

### Users — `AdminUser` only

| Route | Notes |
| --- | --- |
| `GET /api/users` | `filter`, `fields` |
| `POST /api/users` | Requires `user_name`, `type`, `first_name`, `last_name`. `type` is `EndUser` or `AdminUser`. `409` if the username is taken. |
| `GET /api/users/:id` | |
| `PUT /api/users/:id` | |
| `PUT /api/users/update_by_username` | Useful — lets Penciil update without storing Folio ids. |

**No delete.** `UserPolicy#destroy?` is `false`: "No one can delete users."
Deprovisioning is `hidden` on the *role*, not removal of the user.

### Courses — `AdminUser` only

`GET`/`POST` `/api/courses`, `GET`/`PUT` `/api/courses/:id`, plus four autotest
connection endpoints. **No delete.**

### Roles (enrollments) — instructor or admin

| Route | Notes |
| --- | --- |
| `GET /api/courses/:id/roles` | |
| `POST /api/courses/:id/roles` | `type` is `Student`, `Ta`, `Instructor`, `AdminRole` (admin only for `AdminRole`). Optional `section_name`, `grace_credits`, `hidden`. |
| `POST .../roles/create_or_unhide` | Idempotent — the right call for roster sync. |
| `GET`/`PUT` `.../roles/:id` | |
| `PUT .../roles/update_by_username` | |

No delete; `hidden: true` is the unenroll path. `create_or_unhide` +
`update_by_username` together mean **roster sync can be written without storing
any Folio ids** — Penciil usernames are enough.

### Sections

Full CRUD: `GET`, `POST`, `GET/:id`, `PUT/:id`, `DELETE/:id`. The only API
resource with a working delete.

### Assignments

Full CRUD (`except: [:new, :edit]`), and `create`/`update` accept a wide
attribute set: due dates, `message`, `allow_remarks`, `remark_due_date`,
`student_form_groups`, `group_min`/`group_max`, `has_peer_review`,
`assign_graders_to_criteria`, `display_grader_names_to_students`,
`enable_test`, `enable_student_tests`, token settings, and the submission rule
(late policy). Plus:

- `GET .../grades_summary` — **CSV only**
- `GET`/`POST` `.../test_specs`, `GET .../test_files`
- `POST .../submit_file` — the one student-callable endpoint
- `GET`/`POST` `.../starter_file_groups`

### Groups and grading

The richest area. Under `/api/courses/:cid/assignments/:aid/groups`:

| Route | What |
| --- | --- |
| `GET`, `POST`, `GET/:id`, `PUT/:id` | Groups; no delete |
| `GET .../group_ids_by_name` | Name → id lookup |
| `POST :id/add_members` | |
| `POST :id/collect_submission` | Triggers collection |
| `PUT :id/update_marks` | **Writes marks by criterion *name*** |
| `POST`/`DELETE` `:id/extra_marks` | Bonus/deduction |
| `PUT :id/update_marking_state` | `complete` / `incomplete` |
| `GET`/`PATCH` `:id/overall_comment` | |
| `GET`/`POST` `:id/annotations`, `GET annotations` (collection) | Read and write annotations; categories are `find_or_create_by` name |
| `PUT :id/add_tag`, `remove_tag` | |
| `POST`/`PATCH`/`DELETE` `:id/extension` | Per-group extensions |
| `POST :id/add_test_run`, `GET test_results`, `GET test_runs` | Autotester |

Files: `submission_files` (`index` returns a single file's contents with
`filename`, or a zip of the whole submission; `?collected=true` pins the
collected revision), `create`, `create_folders`, `remove_file`, `remove_folder`,
`update`, `destroy`. `feedback_files` full CRUD.

### Grade entry forms (spreadsheet-style marks)

`GET`, `POST`, `GET/:id`, `PUT/:id`, `DELETE/:id`, `PUT :id/update_grades`.
`show` returns **CSV by default and JSON with an explicit `.json` or
`Accept: application/json`**, optionally filtered by `user_names[]`. This is
currently the only structured-JSON marks *read* in the API.

### Tags

Full CRUD per course, instructor-only.

---

## 3. What the API does not cover

Ordered by how much it blocks the plan.

### Needs work for Phase 3 (connect it)

**1. No JSON marks readback for assignments (CSV only).** Marks can be
*written* (`update_marks`) but the only read is `GET .../grades_summary` as
**CSV**. There is no `results` resource in the API namespace at all.

The CSV is more useful than its name suggests. `Assignment#summary_csv`
([`app/models/assignment.rb:815`](../app/models/assignment.rb#L815)) emits one
row per student with group name, the `Student::CSV_ORDER` identity fields, the
total mark, **a column per TA criterion**, and bonus/deductions — under a
two-row header carrying each criterion's `max_mark`. So per-criterion analytics
*is* possible today, with no upstream change.

It is gated on `role.instructor?`, which **our service account passes**:
`current_role` for an `AdminUser` resolves to an `AdminRole`,
`AdminRole < Instructor`, and `Role#instructor?` is `is_a?(Instructor)`. An
`AdminUser` key therefore gets a full summary for any course without being
enrolled in it.

Options for "Marks and results → pulled into Penciil analytics":

- **Parse the `grades_summary` CSV (recommended for Phase 3).** Works today and
  includes per-criterion marks. Costs one request per assignment, and the
  column headers are **I18n-translated display names** — so parse by position
  against the two header rows, never by matching English strings.
- `grade_entry_forms#show.json` — structured JSON, but only for grade-entry
  forms, not assignment marking.
- **Contribute a JSON results endpoint upstream** — still worth doing, but an
  ergonomics fix rather than a blocker.

**2. No grade release.** Releasing marks to students is
`POST /courses/:cid/results/:id/set_released_to_students` — web UI only. The API
can only *observe* release state, and only incidentally: `collect_submission`
checks `results.exists?(released_to_students: true)`
([`groups_controller.rb:457`](../app/controllers/api/groups_controller.rb#L457)).
The plan lists "release marks" as a lecturer/HOD action, so either lecturers do
it on the MarkUs screen, or we contribute the endpoint.

**3. No grader assignment.** `graders#global_actions`,
`grader_groupings_mapping`, `grader_criteria_mapping` and
`marks_graders#{assign_all,randomly_assign,unassign_single}` are all web-UI
routes. `assign_graders_to_criteria` in the assignments API is only the boolean
*mode* flag, not the assignment itself. The plan lists "assign graders" as a
lecturer/HOD action — gap.

Also note **a `Ta` role cannot call the API at all** (`manage?` is
instructor-only), which is consistent with the plan's decision that TAs work in
MarkUs's own themed screen.

### Blocks Phase 4 (Penciil UI)

**4. No criteria / rubric CRUD.** `criteria#{index,create,update,destroy,upload,download}`
are web-UI only. `update_marks` matches criteria by name
(`assignment.criteria.where(name: params.keys)`), so marks can be written
against criteria that already exist — but the criteria themselves can only be
created in the MarkUs UI or by its YAML upload.

This answers the plan's second open question: **rubrics cannot be shared from
Penciil exams into Folio through the API as it stands.** Either they stay
separate (recommended for the pilot), or we contribute criteria CRUD upstream.

**5. Students cannot form groups via the API.** `groups#create` and `add_members`
require instructor. Student-initiated group formation is a web-UI flow
(`student_form_groups` on the assignment controls whether it is allowed). The
plan lists "form groups" as a student action in Penciil's screens — so either
that screen sends students to MarkUs, or we contribute it.

Students *can* submit (`submit_file`) and that is the flow that matters most.

**6. No peer review workflow.** `has_peer_review` is settable on an assignment,
but there is no API for reviewer assignment or peer-review results. Web UI only.

**7. No remark requests.** `allow_remarks`, `remark_due_date`, `remark_message`
are settable; the request/response workflow is web UI only (`is_remark` is
readable in the annotations payload).

### Not needed for phases 1–5

- **Marking schemes** (weighted cross-assignment totals) — no API.
- **Exam templates / scanned exams** — no API. Irrelevant: Penciil core owns exams.
- **Annotation categories** as a resource — no standalone API, but they are
  auto-created by name when adding annotations, which covers the practical need.
- **Deletes generally** — no delete for users, courses or groups. Sections are
  the exception. Expect "hide", not "remove", and note this is not merely an
  API omission: the schema enforces it. Deleting a `Student` role we had just
  created through `create_or_unhide` failed on a foreign key from
  `grade_entry_students`, because adding the role materialised a row for every
  existing grade entry form; deleting the user then failed on `roles`.
  `hidden: true` is the only practical deprovision path, and Penciil's roster
  sync should treat departure as `hidden: true`, never as a delete.

---

## 4. Recommendations

1. **Auth: remote-header mode, with a hard proxy requirement.** Settle the open
   question as `remote_auth_login_url` + `X-Forwarded-User`. Add to the risk
   table: *a client-supplied `X-Forwarded-User` reaching Rails is full account
   takeover* → proxy strips the header, Rails not publicly reachable.
2. **One service `AdminUser`,** key minted by runbook, stored in Penciil's
   secret store. Note in the plan that `users.api_key` is a live credential at
   rest and keys do not expire.
3. **Roster sync needs no Folio ids.** Build it on `create_or_unhide` and
   `update_by_username`, keyed on a stable Penciil username.
4. **Keep rubrics separate for the pilot.** The API cannot carry them, and
   contributing criteria CRUD upstream is not pilot-critical.
5. **Nothing blocks Phase 3.** Marks readback works today through the
   `grades_summary` CSV, per-criterion columns included. Upstream
   contributions, in priority order: (a) grade release, (b) grader assignment,
   (c) JSON results read, (d) criteria CRUD. Every one has a working fallback in
   the MarkUs screen, so none is pilot-blocking.
6. **Phase 4 scope correction.** Of the student/instructor screens the plan
   lists, the API supports *submit* and *view feedback* but not *form groups*,
   and supports *set assignments* but not *assign graders* or *release marks*.
   Either narrow Phase 4 or widen the upstream contributions.

---

## 5. Verified against a running instance

Everything below was exercised on the dev stack (`docker compose up -d`, app at
`http://localhost:3000/csc108`) against MarkUs's seeded `csc108` course, using
the key from [`penciil/scripts/mint_service_api_key.rb`](scripts/mint_service_api_key.rb).

| Check | Result |
| --- | --- |
| `GET /api/users.json` with no `Authorization` | `403` — API is closed by default |
| `GET /api/users.json` with service admin key | `200`, full user list |
| `GET /api/courses.json` | `200` |
| `POST /api/users` with only `user_name`, `type`, `first_name`, `last_name` | `201` — `display_name` is filled in by `after_initialize`, so the four documented fields really are enough |
| Same, with a dot in the username | `422` — see the join-key constraint above |
| `POST .../roles/create_or_unhide`, run twice | `201` then `200` — **idempotent, safe to re-run for roster sync** |
| `PUT .../roles/update_by_username` | `200` — no Folio ids needed anywhere in roster sync |
| `GET .../assignments/:id/grades_summary` with the **admin** key | `200`, full CSV — confirms `AdminRole` satisfies `instructor?` |

The `grades_summary` shape, confirmed on assignment `A1`:

```
Group name,User Name,Last Name,First Name,Section,ID number,Email,Total Mark,et,eius,maiores,quaerat,sed,recusandae,natus,vitae,Bonus/Deductions
 , , , , , ,Out Of,19.0,4.0,4.0,4.0,1.0,2.0,2.0,1.0,1.0,""
c5anthei,c5anthei,George,Antheil,LEC0101,0385711107,antheil.george@example.com,0,,,,,,,,,
```

Row 1 is headers, row 2 carries each column's maximum (the literal `Out Of`
label lands in the last identity column, not its own), and the criterion names
here (`et`, `eius`, …) are seed-data lorem — in a real course they are the
instructor's criterion names. Two things for the Phase 3 importer:

- **Parse by position against the two header rows**, not by matching header
  text. The identity headers are I18n display names and the criterion headers
  are instructor-authored free text.
- Criterion columns are `assignment.ta_criteria` in order, so the column set
  differs per assignment. Read the header rows per assignment rather than
  assuming a fixed schema.
