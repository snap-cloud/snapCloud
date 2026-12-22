# Roles and who can change them

The rule lives in one place: `settable_roles_for` in `models/users.lua`.
`assert_can_set_role` (validation.lua) and the role menu on the user page both
use it.

| Who | Can set |
| --- | --- |
| Admin | moderator, reviewer, standard or banned, on any account that is not an admin |
| Moderator | reviewer, standard or banned, on accounts below moderator |
| Admin or moderator, on a learner account | student or banned only |
| Anyone else | nothing |

Nobody can change their own role.

## Admins are set from the server console only

The site never grants the admin role and never changes an admin's role. That
way a stolen moderator or admin session cannot create a new admin or lock the
real ones out. To add or remove an admin, run this on the server as the
`cloud` user (adjust the database name for staging):

    psql snapcloud -c "UPDATE users SET role = 'admin' WHERE username = 'someone';"
    psql snapcloud -c "UPDATE users SET role = 'standard' WHERE username = 'someone';"

Then ask the person to log out and in again. To end their other sessions use
"log out everywhere" on their profile page.
