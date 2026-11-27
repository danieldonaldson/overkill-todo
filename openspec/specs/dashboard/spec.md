# dashboard Specification

## Purpose
Defines the signed-in area of the app: the header and navigation shared by its
pages, how those pages appear and how a Member moves between them, and how the
dashboard learns and keeps up to date who is signed in.

## Requirements

### Requirement: The dashboard appears without waiting for the account check
When a browser that holds a session opens a dashboard page, the dashboard SHALL
show the page at once, without a full-screen loading indicator, and SHALL
confirm the signed-in account with the server in the background unless the
account details remembered in the browser tab were confirmed by the server
under an access token that has not yet expired. Unverified accounts SHALL
always be confirmed. Parts of the page that show account details SHALL use the
account details remembered in the browser tab, or a placeholder when none are
remembered, until the check answers. Every request a page makes SHALL still be
authorised by the server.

#### Scenario: Returning Member sees the page at once
- **WHEN** a Member who used the dashboard earlier in this tab reloads the Settings page
- **THEN** the header and Settings content, with the Member's email, are shown before the account check answers
- **AND** no full-screen loading indicator appears

#### Scenario: New tab shows placeholders for account details
- **WHEN** a Member with a session opens the dashboard in a new tab
- **THEN** the header and page layout are shown at once, account-specific details show placeholders
- **AND** the placeholders are replaced with the Member's details when the account check answers

#### Scenario: Reloading soon after a check asks the server nothing
- **WHEN** a Member whose account was confirmed in this tab reloads a dashboard page before the access token used for that check expires
- **THEN** the page shows the remembered details and the server is not asked who is signed in

#### Scenario: Reloading after the token expires checks again
- **WHEN** a Member reloads a dashboard page after the access token used for the last check has expired
- **THEN** the account is confirmed with the server in the background

#### Scenario: Remembered details are corrected by the check
- **WHEN** the account check runs and the account details remembered in the tab differ from what the server returns (for example a password was set from another tab)
- **THEN** the dashboard updates to show the server's details without a reload

#### Scenario: The site root opens the dashboard
- **WHEN** a Member with a session opens the site root
- **THEN** they land on the dashboard Home page without the sign-in page being shown on the way

#### Scenario: Visitor at the site root
- **WHEN** a Visitor whose browser has never signed in opens the site root
- **THEN** they land on the sign-in page without any dashboard content being shown

#### Scenario: Visitor never sees the dashboard
- **WHEN** a Visitor whose browser has never signed in, or has signed out, opens any dashboard page directly
- **THEN** they are sent to the sign-in page before any dashboard content is shown

#### Scenario: Session has expired
- **WHEN** a Member's browser holds a session that the server no longer accepts and they open a dashboard page
- **THEN** the dashboard may be shown briefly, then they are sent to the sign-in page with the session-expired notice
- **AND** no data from the server is shown, because the server refused every request

#### Scenario: Unverified email
- **WHEN** a Member whose email is not verified opens a dashboard page
- **THEN** they are sent to the email verification page once the account check answers

#### Scenario: Server unavailable during the check
- **WHEN** a Member opens a dashboard page and the account check cannot reach the server
- **THEN** the Member stays on the page with any remembered details, and sees a notice that the dashboard could not reach the server, with a retry option
- **AND** choosing retry repeats the check, and the notice disappears when it succeeds

### Requirement: The dashboard header stays in place between dashboard pages
When a Member moves from one dashboard page to another using the dashboard
navigation or the browser's back and forward buttons, the dashboard SHALL keep
its header and navigation on screen without rebuilding them, SHALL replace only
the page content, and SHALL NOT show a full-screen loading indicator.

#### Scenario: Moving between dashboard pages keeps the header
- **WHEN** a Member on the dashboard Home page selects Settings in the navigation
- **THEN** the Settings content is shown
- **AND** the header and navigation were not removed or redrawn during the move
- **AND** no full-screen loading indicator appeared

#### Scenario: The current page is highlighted after a move
- **WHEN** a Member moves from Home to Settings
- **THEN** the navigation marks Settings as the current page and no longer marks Lists

#### Scenario: Back and forward keep the header
- **WHEN** a Member moves from Home to Settings and then presses the browser's back button
- **THEN** the Home content is shown, Lists is marked as the current page, and the header was not rebuilt

#### Scenario: Header stays on a small screen
- **WHEN** a Member on a phone-width screen moves between dashboard pages
- **THEN** the compact navigation stays in place and marks the new current page

#### Scenario: Several moves, one account check
- **WHEN** a Member opens the dashboard and then moves Home → Settings → Home
- **THEN** the server was asked who is signed in at most once

### Requirement: One up-to-date record of the signed-in account
The dashboard SHALL keep a single record of the signed-in account for the
browser tab. A change a Member makes to their own account on one dashboard page
SHALL be reflected on every part of the dashboard in that tab without
reloading, including after moving to another dashboard page.

#### Scenario: Setting a password is remembered across pages
- **WHEN** a Member without a password sets one on Settings, moves to Home, and returns to Settings
- **THEN** Settings offers "Change password", not "Set a password"

#### Scenario: Unlinking Google is remembered across pages
- **WHEN** a Member unlinks Google on Settings, moves to Home, and returns to Settings
- **THEN** Settings shows Google as not linked

#### Scenario: Scheduled deletion is remembered across pages
- **WHEN** a Member schedules account deletion on Settings, moves to Home, and returns to Settings
- **THEN** Settings shows the scheduled deletion date and the option to cancel it

#### Scenario: A failed change leaves the record unchanged
- **WHEN** a Member tries to unlink Google and the server refuses or cannot be reached
- **THEN** an error is shown and Settings, on this and later visits in the tab, still shows Google as linked

#### Scenario: Other tabs are not updated live
- **WHEN** a Member changes their account in one tab while a dashboard page is open in another tab
- **THEN** the other tab shows the change after its next load, and the server's view is authoritative in both

### Requirement: Signing out is prompt and complete
When a Member signs out from the dashboard, the dashboard SHALL discard its
record of the signed-in account and the browser's session hint at once, SHALL
ask the server to end the session, and SHALL show the sign-in page within one
second even if the server is slow or cannot be reached.

#### Scenario: Sign out
- **WHEN** a Member selects Log out on Settings
- **THEN** they are shown the sign-in page and the server is asked to end the session

#### Scenario: Sign out then use the back button
- **WHEN** a Member signs out and then presses the browser's back button
- **THEN** no dashboard content for that account is shown, and they end up on the sign-in page

#### Scenario: Sign out while the server is unavailable
- **WHEN** a Member signs out and the server cannot be reached or does not answer
- **THEN** they are shown the sign-in page within one second, and opening a dashboard page afterwards sends them to sign-in

### Requirement: Admin-only pages stay limited to Admins
The Admin navigation entry SHALL be shown only when the account is known to be
an Admin or a Super Admin. The Admin page SHALL never show the user list to an
account that is not an Admin, and SHALL send such an account to the dashboard
Home page.

#### Scenario: Member does not see the Admin entry
- **WHEN** a Member who is not an Admin opens the dashboard or moves between its pages, including before the account check answers
- **THEN** the navigation never shows the Admin entry

#### Scenario: Member opens the Admin page directly
- **WHEN** a Member who is not an Admin opens the Admin page's address directly
- **THEN** no user list is shown, and they are sent to the dashboard Home page

#### Scenario: Admin moves to the Admin page
- **WHEN** an Admin moves from Home to Admin using the navigation
- **THEN** the user list is shown, Admin is marked as the current page, and the header was not rebuilt

### Requirement: A crashing panel is contained
When a dashboard panel (Lists, Settings, Admin) or the dashboard header fails
with a script error while it is shown or updated, the dashboard SHALL replace
only that part with a short message and a "Try again" action, and SHALL keep
the rest of the dashboard (header, navigation, other pages) working. "Try again"
SHALL rebuild that part without reloading the page. The message SHALL NOT show
the error's text or stack. The same SHALL apply to the forms on the sign-in,
register, verification, password reset and set-password pages.

#### Scenario: Settings panel crashes
- **WHEN** the Settings panel throws a script error while it is shown
- **THEN** the panel area shows a short failure message with "Try again"
- **AND** the header and navigation still work, and moving to Home shows the lists normally

#### Scenario: Try again succeeds
- **WHEN** a Member chooses "Try again" after a panel failed because of a temporary problem
- **THEN** the panel is shown again without a page reload

#### Scenario: Try again fails again
- **WHEN** a Member chooses "Try again" and the panel fails again
- **THEN** the failure message is shown again and the page stays usable

#### Scenario: Header crashes
- **WHEN** the dashboard header throws a script error
- **THEN** the page content stays visible and usable, and the header area shows the failure message with "Try again"

#### Scenario: Sign-in form crashes
- **WHEN** the sign-in form throws a script error while a Visitor is on the Login page
- **THEN** the form area shows the failure message with "Try again" and a link to reload the page

#### Scenario: No error details shown
- **WHEN** any panel or form shows the failure message
- **THEN** the message contains no error text, stack or trace ID

#### Scenario: Mobile
- **WHEN** a panel fails on a phone-sized screen
- **THEN** the failure message and "Try again" fit the panel area without horizontal scrolling

#### Scenario: List panel crashes
- **WHEN** the panel showing a list throws a script error
- **THEN** its area shows the failure message with "Try again", and the header and navigation still work

### Requirement: Lists are part of the dashboard navigation
The dashboard navigation SHALL include Lists. A list page SHALL show the
Member's lists in a picker, marking the open one, next to its todos. On a
phone-width screen the picker SHALL be a drawer. Moving between lists SHALL
keep the dashboard header in place, as for other dashboard pages.
The dashboard home page (`/dashboard`) SHALL show the Member's lists with no
list open. The navigation's Lists entry SHALL lead there and be marked there
and on every list page; there SHALL be no separate Home entry.

#### Scenario: Home shows the lists
- **WHEN** a Member opens `/dashboard`
- **THEN** their lists, or the empty state, are shown with no list open, Lists is marked as the current page, and no placeholder text is shown

#### Scenario: Open Lists from the navigation
- **WHEN** a Member selects Lists in the navigation
- **THEN** their lists, or the empty state, are shown, Lists is marked as the current page, and the header was not rebuilt

#### Scenario: Move between lists
- **WHEN** a Member selects another list and then presses the browser's back button
- **THEN** each list is shown in turn at its own address, with its entry marked in the picker, and the header was not rebuilt

#### Scenario: Slow answers arrive out of order
- **WHEN** a Member opens one list and, before it has loaded, opens another
- **THEN** the page shows the second list, whichever answer arrives last

#### Scenario: Phone
- **WHEN** a Member on a phone-width screen opens a list and then its picker
- **THEN** the picker opens as a drawer, closes when a list is chosen, and nothing needs horizontal scrolling

#### Scenario: Touch
- **WHEN** a Member on a touch screen scrolls a long list by swiping over its todos
- **THEN** the list scrolls and no todo is moved by accident

#### Scenario: Visitor opens a list address
- **WHEN** a Visitor whose browser has never signed in opens a list's address
- **THEN** they are sent to the sign-in page before any dashboard content is shown

### Requirement: List pages load without blocking the dashboard
A list page SHALL show the header and page layout at once, with placeholders
until its lists and todos load. If they can't be loaded, the page SHALL show a
failure message with a retry option and SHALL NOT show an empty state or "list
not found".

#### Scenario: Slow server
- **WHEN** a Member opens a list page and the server is slow
- **THEN** the header and layout appear at once, with placeholders for the lists and todos

#### Scenario: Server or database unavailable
- **WHEN** a Member opens a list page and the server can't be reached or can't read its data
- **THEN** the page shows a failure message with retry, and retrying after recovery shows the list

#### Scenario: Lists load but todos fail
- **WHEN** the Member's lists load but the open list's todos don't
- **THEN** the picker is usable and only the todos area shows the failure message

#### Scenario: Another account signs in
- **WHEN** a Member signs out and another Member signs in, in the same tab
- **THEN** no list or todo of the first Member is shown at any point

### Requirement: List changes appear at once and save in the background
Every change to a list or todo, except a list deletion awaiting the server's
answer, SHALL appear on screen before the server answers. Changes made in one
tab SHALL be saved in the order they were made and SHALL NOT conflict with each
other. A failed save SHALL be undone on screen with a short message, keeping
other saved or pending changes and any text the Member typed. When it is not
known whether a save took effect, the dashboard SHALL show what the server has
once it can be reached.

#### Scenario: Change appears at once
- **WHEN** a Member marks a todo done while the server takes 3 seconds to answer
- **THEN** it is shown done at once and stays done after the answer

#### Scenario: Rapid edits in one tab
- **WHEN** a Member marks a todo done, not done and done again, and renames it, before the first save is answered
- **THEN** the todo ends done with the new title, on screen and after a reload, with no note that it changed elsewhere

#### Scenario: Edit a todo that is still being added
- **WHEN** a Member adds a todo and renames, completes or deletes it before the addition is answered
- **THEN** both changes take effect

#### Scenario: Save fails
- **WHEN** a Member renames a todo and the server answers with an error
- **THEN** the old title is shown again with a short message, and the typed title can be submitted again

#### Scenario: Addition fails
- **WHEN** a Member adds a todo and it can't be saved
- **THEN** it is removed from the list with a short message and its title can be submitted again

#### Scenario: One of several saves fails
- **WHEN** a Member changes three different todos and the second save fails
- **THEN** only the second change is undone

#### Scenario: An earlier change to the same todo fails
- **WHEN** a Member makes two changes to one todo and the first can't be saved
- **THEN** the todo ends up as the server has it, with one message, and no change is shown that was not saved

#### Scenario: Move fails
- **WHEN** a Member moves a todo and the move can't be saved
- **THEN** the order returns to the server's, with a short message

#### Scenario: Unknown outcome
- **WHEN** the connection drops after a rename is sent and later returns
- **THEN** the page shows the title the server has

#### Scenario: Signed out part-way
- **WHEN** a Member's session is no longer accepted while a change is being saved
- **THEN** they are sent to the sign-in page with the session-expired notice, and the change is not shown as saved

#### Scenario: Moving to another dashboard page while saving
- **WHEN** a Member changes a todo and moves to Settings before it is saved
- **THEN** the save continues, and if it fails they see a short message

#### Scenario: Closing the tab while saving
- **WHEN** a Member closes or reloads the tab while a change is unsaved
- **THEN** the browser asks them to confirm leaving, where the browser supports it

#### Scenario: Messages are announced
- **WHEN** a save fails or a todo changed or was deleted elsewhere
- **THEN** the message is announced to assistive technology without moving focus

### Requirement: A tab never saves to an account it doesn't show

Every change made in a dashboard tab SHALL be sent for the account that tab
showed when the Member acted, including when it is sent again after the session
was refreshed. When it is refused because another account is signed in, the tab
SHALL save nothing, SHALL NOT send it again, SHALL remove the previous account's
data and unsaved text, SHALL show the signed-in account, and SHALL say once that
nothing was saved.

#### Scenario: Another Member signed in from a second tab

- **WHEN** Member A's tab is open, Member B signs in from a second tab, and a list is created in the first tab
- **THEN** B's account gets no list, the first tab shows B's lists, and one message says nothing was saved

#### Scenario: The account changes while a save is on its way

- **WHEN** a change is made as A, its session has to be refreshed, and B signs in before it is sent again
- **THEN** it is refused and B's account is unchanged

#### Scenario: Several unsaved changes

- **WHEN** three list changes are waiting as the account changes
- **THEN** none is saved and one message is shown

#### Scenario: Settings change

- **WHEN** a Member changes the password, unlinks Google, or asks for or cancels deletion in a tab showing another account than the one signed in
- **THEN** nothing changes on either account and the tab shows the signed-in account

#### Scenario: Admin change

- **WHEN** an Admin page is open and a Member without that role signs in from another tab, and a role is then changed on the Admin page
- **THEN** nothing changes and the Admin page is no longer shown

#### Scenario: Account check unavailable

- **WHEN** a change is refused this way and the account can't then be loaded
- **THEN** the previous account's data is gone and the existing "can't reach the server" notice with retry is shown

#### Scenario: Signed out elsewhere

- **WHEN** the session ended in another tab and nobody has signed in
- **THEN** the Member is sent to sign in, as today

#### Scenario: Page opened before the release

- **WHEN** a tab opened before this was released makes a change
- **THEN** it is saved as before
