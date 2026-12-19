# Changelog

## Sequel Plus 2.0.8

Upgrading from 2.0.7.

- Version **2.0.8**.

### MySQL and PostgreSQL: ER diagram
- **Database ▸ Show ER Diagram…** opens a window with the selected database's tables (in a PostgreSQL tab, the selected schema's), each with its columns and their types, and a line for each foreign key: a crow's foot at the referencing column, a bar at the referenced one. **PK** and **FK** mark key columns. Views, PostgreSQL partitions and keys to another database or schema are left out.
- The toolbar has an **ER Diagram** button right after **Users** that does the same. A toolbar layout you saved earlier gets it once; if you remove or move it with Customize Toolbar, that sticks.
- Tables are laid out automatically: referenced tables to the left of the tables that reference them, tables without foreign keys after the rest. Drag a table to move it; **Arrange** lays them out again. Click a table to highlight its foreign keys.
- **Find Table** jumps to a table by name. Zoom in and out, or **Zoom to Fit** to see the whole diagram. **Reload** reads the tables again.
- **Export…** saves the diagram as a PNG (at double resolution) or a PDF, always light, without the selection.
- The diagram is read in the background, so the tab stays usable. It is read-only: nothing is changed in the database. Closing the tab closes its diagram windows.

### MySQL: Delete Database asks for the name
- **Database ▸ Delete Database…** in a MySQL tab now asks you to type the database's name, as PostgreSQL's does. **Delete** stays disabled until the name matches exactly, and **Cancel** deletes nothing. It was a Delete / Cancel alert.

### MySQL and PostgreSQL: mark a connection as production
- The connection editor has a **Production** checkbox under the colour, on the Standard, Socket and SSH tabs, for MySQL and PostgreSQL favorites. It is saved with the favorite.
- A production favorite shows a red **PRODUCTION** badge in the favorites list. While it is open, its tab is red, its name starts with "PRODUCTION · ", and a red PRODUCTION band with the connection's name runs under the title bar, so a production database is hard to mistake for a test one. Saved sessions keep the flag.
- Sequel Plus for Android reads the same flag when it imports your favorites, so production connections arrive marked.
- With a production connection open, the MySQL table list's **Filter** box stays in place under the PRODUCTION band (it was pushed out of view, and the table list shrank).
- On a production connection, every change made in a data grid asks first: a row saved in MySQL's Content view, a cell saved in PostgreSQL's Content view, a row added or duplicated, and a cell saved in either app's Query results (from the cell, the field editor, a date or foreign key picker, or the value popover). The alert names the connection and the table and lists each change as old → new. **Cancel** is the default (Return and Escape), so nothing is written by a stray keypress; **Save** takes a click or ⌘S. After Cancel your edit stays: a MySQL row stays selected and being edited, a cell (or the field editor) opens again with what you typed, the value popover keeps its text, and a new PostgreSQL row stays to be finished. Deleting rows asks as before.

### Sync favorites between your Macs and Sequel Plus for Android
- **Settings ▸ Sync** signs this Mac in to Sequel Plus Sync. Sync is by invitation: enter your email, the invitation code you were emailed and a password to create the account, then sign in with the same email and password on your other Macs and in Sequel Plus for Android. Everything is encrypted with your account password before it leaves the Mac, so only you can read it.
- After signing in you choose what syncs. **Favorites only** syncs your MySQL and PostgreSQL favorites with their Production mark, their groups (open or closed) and their order; passwords and SSH key files stay in this Mac's Keychain. **Favorites and passwords** also syncs the passwords and the SSH key files your favorites use, which then leave the Keychain; the pane warns that anyone who knows your account password can read them. The choice is the account's, so all your devices follow it.
- Sequel Plus for Android reads and writes the same account: a favorite marked Production on one device is marked on the others, a group opened or closed in the favorites list on one is opened or closed on the others, and a favorite deleted on Android or another Mac is removed here too, also with **Favorites only**.
- With **Favorites and passwords**, the **Default Keys** (Settings ▸ SSH Keys) are one list shared by your Macs and Sequel Plus for Android: a key added, removed or moved on one device is added, removed or moved on the others, with its passphrase. A key that arrives from another device is saved in Sequel Plus's own folder (never in `~/.ssh`) unless the same file is already there. The Favorites and passwords warning now names them.
- **Sync query scripts** is off until you turn it on; it also syncs the Query editor's text of each favorite.
- **Sync query favorites** is off until you turn it on (Settings ▸ Sync, and the choice shown after signing in): the Query tab's Favorites menu syncs with your other Macs and Sequel Plus for Android, MySQL's global favorites and PostgreSQL's each as their own list (favorites saved in a `.spf` file stay in it). Adding, editing, renaming, removing and reordering a favorite reach your other devices; the same favorite added on two devices becomes one; an edit wins over a removal elsewhere, and when the same favorite's query was edited on two devices the later edit wins and the other query is kept in Sync's Backups folder. Turning it off removes the favorites from the account, never from a device. Until the sync service takes query favorites, they wait without an error.
- Changes made on this Mac are sent a few seconds after you make them (favorites, and query scripts when they sync), and at the next launch if the app quit first. **Auto sync** sets how often this Mac checks for changes from your other devices: every minute, 5 (the default), 10, 15 or 30 minutes, every hour, every 4 hours, every day, or Off; it is this Mac's own setting. **Sync Now** always syncs. The pane shows when the last sync was, lists your devices (any of them can be signed out from here), and lists passwords macOS wouldn't hand over without asking, with **Read from Keychain** to allow them.
- Sync asks before it could lose anything. The first time a Mac with favorites joins an account that has some, it asks whether to **Merge** them, use this Mac's or use the account's. If a sync would delete more than 10 of your favorites, or more than a quarter of them, it lists them and asks first; **Keep Them** keeps them and puts them back on your other devices. The same goes the other way: if this Mac lost or removed that many favorites (an empty or missing favorites file included), it asks before removing them from all your devices; **Restore Them** brings them back from your account. A backup of your favorites, and of a query script about to be replaced, is made before sync changes them.
- **Sign Out** keeps your favorites on this Mac and writes synced passwords back to the Keychain. SSH key files that came from your other devices stay in Sequel Plus's Data/Sync/Keys folder, because your favorites still use them. If macOS won't let Sequel Plus write a password back, Sign Out stops and says so, and the passwords stay in the sync store until you allow it.
- If you forget your sync password, **Forgot password?** emails a code to set a new one. The synced data can't be recovered without the old password: the account starts empty, this Mac's favorites are synced to it again, and your other devices must sign in with the new password.
- With **Favorites and passwords**, a favorite's SSH key file reaches Sequel Plus for Android again after an earlier Android version had cleared it in the account (the favorite showed Default keys there): when the account names no key for a favorite whose key is still on and whose key file this Mac can read, this Mac sends its key again. A key turned off on another device stays off.

### Settings ▸ SSH Keys
- A new **SSH Keys** pane keeps your SSH keys as copies in Sequel Plus's own folder, in two sections. **Default Keys**: the keys an SSH connection set to Default Keys tries, in order, before ssh's own keys in `~/.ssh` and the ssh-agent (which keep working as before). **Other Keys**: the keys a connection can choose that aren't tried by default. Each key shows the favorites that use it.
- **Add…** (in either section) copies the private key files you choose into the folder; a `.pub` file or anything that isn't a private key is refused, and your original files are left as they are. Default Keys has **Remove**, **Move Up** / **Move Down**; Other Keys has **Remove** and **Make Default**; both have **Passphrase…**, which saves the key's passphrase in the Keychain so connecting doesn't ask for it. Removing a Default Key a favorite uses moves it to Other Keys; an Other Key a favorite uses can't be removed (the alert names the favorites). A key whose file is gone shows **Missing**.
- Once, when this version first starts, your favorites' keys move into the folder: a favorite on `~/.ssh/id_rsa` is set to **Default Keys** and id_rsa becomes the first Default Key; a favorite on another key file uses a copy of it, as an Other Key. Saved key passphrases go with the copies, and your favorites are first saved as they were to `Favorites before SSH Keys.plist` (Sequel Plus's Data folder). Keys that arrive from your other devices are saved in the same folder.
- A favorite's key that couldn't be read then (a key in iCloud Drive, which macOS lets Sequel Plus read only once you allow it) is copied in at a later launch, as soon as it can be read. Until then Settings ▸ SSH Keys lists those keys under Other Keys with **Copy Keys In…**, which copies them and points the favorites at the copies; for a key it can't read it asks you to choose that key's folder, which lets Sequel Plus read it.
- The connection editor's SSH tab (MySQL and PostgreSQL) has an **SSH Key** pop-up under SSH Password (which now always shows): **Default Keys**, **No SSH key** (a password only: ssh uses no key, not even the ssh-agent's), your Default Keys and Other Keys by name (never their location), and **Manage SSH Keys…**, which opens Settings ▸ SSH Keys. A key file is no longer chosen there. **No SSH key** syncs with Sequel Plus for Android's No key (password only).

### Settings
- The Settings window is wider, so all its icons show in the toolbar (Sync, SSH Keys and others no longer hide behind the » menu). Each pane sits centred in it.

### Table list
- MySQL and PostgreSQL table sizes in the table list are written in B, KB, MB, GB and TB (MySQL showed KiB, MiB, GiB; PostgreSQL showed bytes and kB). PostgreSQL's Table Info sizes and the Reduce Storage results use the same units.

### Value popover: Export as File…
- The value popover (a cell's whole text, with Format JSON / XML / HTML) has **Export as File…** at the bottom left. It exports the text as shown, formatted or not, to a UTF-8 file. The export panel's **Format** menu picks JSON, XML, HTML or Plain Text; it starts on the format you last clicked, else on what the text looks like, and the file is named after the column. It only writes the file, never the database, so it is also there for values you can't edit.

### PostgreSQL Content: a table keeps its filter
- As in MySQL's Content view, a table you go back to in the same tab is shown as you left it: its filter rows as typed, the filter applied (the filter bar opens for it), its sort and its page. A filter or sort on a column the table no longer has is dropped. Following a foreign key link still opens its table with just the link's filter.

### Data grid icons
- The value popover icon and the foreign key picker icon have swapped: a TEXT or JSON cell's value icon is now the list (☰), and a foreign key cell's picker icon is now the document with a magnifying glass, in the Content and Query grids of MySQL and PostgreSQL.
- On a text foreign key cell the value icon (☰) is now just right of the foreign key arrow, not left of it; the picker icon stays at the right edge. As in Sequel Plus for Android.

## Sequel Plus 2.0.7

Upgrading from 2.0.6.

- Version **2.0.7**.

### Updates are checked every time Sequel Plus starts
- With automatic checks on (Preferences ▸ Auto Update), Sequel Plus now asks GitHub for a newer release a few seconds after every launch. Before, a launch checked only if the last check was longer ago than the interval (a day by default), so restarting the app soon after a release came out didn't find it.
- While the app stays open, it still checks again hourly, daily or weekly, as set. A skipped version stays quiet, and with automatic checks off nothing is checked.

### MySQL and PostgreSQL: a cell's icons work on a selected row
- Clicking the value icon of a TEXT or JSON cell in a row that was already selected opened the field editor sheet instead of the value popover (the first click on a row worked, so it seemed to depend on the table). The same click on the ☰ picker icon or the foreign key arrow could start editing the cell instead. A click on any of these icons now always does what the icon says, selected row or not, in the Content and Query grids of both MySQL and PostgreSQL.

### MySQL: the value popover opens on text columns with a binary collation
- Clicking the value icon of a CHAR or VARCHAR column with a binary collation (such as `utf8mb4_bin`) did nothing: MySQL marks such columns as binary, so their values arrive as bytes, and the popover only took text. It now shows them as the text the grid shows, and saves them, in the Content and Query views.

### MySQL: closing a tab right after its filter changed no longer crashes
- The MySQL Content filter resizes itself a moment after its rows change. If the tab closed in that moment (for example, right after it opened), the resize could reach the filter's freed rows and crash the app. The filter now keeps its rows until it is done with them.

## Sequel Plus 2.0.6

Upgrading from 2.0.5.

- Version **2.0.6**.

### MySQL and PostgreSQL: pick a foreign key's value in one click
- In the **Content** view, a foreign key cell the value picker serves (a single-column key, not binary) shows a list icon (☰) at the right edge of the cell, with the arrow just left of it, NULL cells included. Clicking it is the same as starting to edit the cell: the picker opens under it, **Choose** puts the key into the cell's editor, and Return saves it (Escape drops it). With **Edit All Fields in Pop-up Sheet** on, it opens the field editor sheet, whose **Choose…** opens the picker.
- The icon isn't shown on the row being edited, where the table can't be edited (a view, a table without a key), or with **Preferences ▸ Tables ▸ Open the value picker when editing a foreign key** off.

### MySQL and PostgreSQL: read, format and edit text values in a popover
- In the **Content** view and in **Query** results, every value of a text column (CHAR, VARCHAR, TEXT, JSON, and in PostgreSQL also XML), whatever its length, shows a small document icon at the right of its cell, a little apart from the text (left of the foreign key arrow when the cell has one). NULL shows it too: the popover opens empty, titled NULL, so you can type a value into it, and nothing changes until you do. Numbers, dates, binary values (BLOB, VARBINARY, bytea) and primary key columns don't show it (in PostgreSQL Query results primary keys aren't told apart).
- Clicking the icon opens the whole value in a popover under the cell, exactly as it is stored. Nothing is formatted until you click **JSON**, **XML** or **HTML**, which lays the text out once: only whitespace between parts of the value changes. JSON keeps its key order and number text; XML and HTML keep entities, comments and the contents of `<pre>`, `<script>` and `<style>`, and HTML only breaks lines around block elements, so it renders the same.
- Once formatted, the text is in color: JSON keys purple, strings red, numbers blue, `true` / `false` / `null` orange; XML and HTML tag names blue, attribute names orange, attribute values red, comments and declarations grey, entities purple. The colors follow light and dark mode, stay while you compact or type, and go with Revert. They are only drawn: the value saved, copied or undone is plain text. Values over 512 KB stay uncolored.
- Line numbers run down the left side. Once formatted, lines that start a block spanning several lines (a JSON object or array, an XML or HTML element or comment) get a ▾: click it to fold the block to `⋯` (▸ unfolds), ⌥-click to fold or unfold every block at that level. Folded lines keep their real numbers. Clicking the `⋯`, or moving the cursor into it, unfolds it; typing, Format, Compact and Revert unfold everything. Folding only hides: Save, copy and undo still work on the whole value. Values over 512 KB get line numbers but no folding.
- **Compact** removes that formatting again (so a value saved compacted takes less space), **Revert** puts the stored value back, and ⌘Z undoes either, like typing.
- Formatting never changes the field. Only **Save** (⌘↩) writes, saving the text exactly as shown, the same way an edit in the cell is saved. If the server refuses it, the popover stays open with the server's message and your text. Where the cell can't be edited (a read-only query result, for example), the popover only has **Close**.
- Closing after typing asks before discarding your changes; formatting alone never asks. Reloading, paging, filtering, another table or a new query closes the popover without writing. It remembers its size.
- A MySQL text value not loaded yet (**Load BLOB/TEXT fields only when needed**) shows the icon too; clicking it loads the value first.

## Sequel Plus 2.0.5

Upgrading from 2.0.4.

- Version **2.0.5**.

### MySQL and PostgreSQL: pick a foreign key's value from the referenced table
- In the **Content** view, editing a cell of a foreign key opens a pop-up under the cell listing rows of the referenced table, as in DataGrip. You no longer have to look the key up. The referenced (key) column comes first, in bold, and the row holding the cell's current value is tinted.
- Type in the **search box** to narrow the list. It matches what you type anywhere in the shown columns, ignoring case, and highlights the matches. `%`, `_` and quotes are matched as typed. **+ Condition** adds column / operator / value rows, and every condition must match along with the search. Text columns offer contains, starts with, = and ≠. Numbers, dates and times offer =, ≠, <, ≤, >, ≥ and between. Every column offers is NULL and is not NULL.
- The **⚙︎** menu chooses which columns the list shows. Ticking or unticking takes effect at once, and the menu stays open. **Show All Columns** and **Reset to Default** are at the bottom. The choice is remembered for that table on that server and database, whichever foreign key opens it.
- Rows load 200 at a time, in key order. **Load more**, or moving down past the last row, fetches the next 200. ↑/↓ move the selection, and Return or a double-click chooses.
- **Choose** puts the key into the cell's editor. Return saves it, or Escape drops it, as with any edit. **NULL** (when the column allows it) puts the NULL placeholder there instead. **Type a value…** edits the cell as text. **Cancel**, Escape or a click outside leaves the cell as it was.
- With **Edit All Fields in Pop-up Sheet** on, the field editor sheet of a foreign key cell has a **Choose…** button. It opens the same pop-up, and the chosen value replaces the sheet's text.
- The pop-up only reads the referenced table. It runs in the background on the tab's own connection, so a big table never blocks the window. If the table can't be read, the server's message takes the list's place.
- Keys over more than one column, and binary keys (MySQL BINARY, VARBINARY and BLOB; PostgreSQL bytea), keep the normal in-cell editor. So does every cell that isn't a foreign key.
- To turn it off, clear **Preferences ▸ Tables ▸ Open the value picker when editing a foreign key** (on by default). Foreign key cells then edit exactly as before, and the sheet has no Choose….

### MySQL and PostgreSQL: Server Processes in one layout, with connections against the limit
- **Database ▸ Show Server Processes…** opens a window of its own, "Server Processes on <connection>", laid out the same for both databases. The top left says how many connections the server has open against its limit, for example "12 of 151 connections"; it is read again on every refresh and turns red once only superusers could still connect. The filter sits at the top right, the list between. Along the bottom: the row count ("12 rows", or "3 of 12 rows" while filtered), **Auto Refresh** and how often, then the buttons, 12 points apart.
- **MySQL** counts `Threads_connected` against `max_connections`. Its window keeps everything it had: **Save As...**, **Refresh** (⌘R), **Kill Query** and **Kill Connection** (now buttons as well as in the list's contextual menu), **Close** (Escape), the ⚙︎ menu with Show Process ID and Show FULL Process List, column sorting and remembered column widths. The auto refresh interval moved from the ⚙︎ menu to its own menu beside Auto Refresh (every second, 2, 5, 10, 30 or 60 seconds, or **Custom…**; a custom interval is listed there too).
- **PostgreSQL** counts client connections only, against `max_connections`, and says how many of those are reserved for superusers (`superuser_reserved_connections`). A new **Type** column tells client connections apart from the server's own background processes (autovacuum, checkpointer…), which don't count against the limit. Its buttons are Refresh, Cancel Query, Kill Connection and Close.
- PostgreSQL's Server Processes was a sheet over the tab; now you can keep it open beside the tab, move, resize or minimize it, and still use the tab and its other sheets. Choosing the menu item again brings it to the front, read again. Each tab has its own, and closing the tab closes it. Its Auto Refresh setting and interval are remembered, and a refresh that is still reading (say, behind a long query on the tab's connection) is never started again on top of itself.
- Kill Connection still closes the selected connection, and Cancel Query (PostgreSQL) or Kill Query (MySQL) stops only its statement. Both ask first.

### PostgreSQL and MySQL: connections, exports and tooltips say Sequel Plus
- PostgreSQL connections now name themselves **Sequel Plus** (`application_name`), so Server Processes and the server's own `pg_stat_activity` show them as Sequel Plus instead of Sequel Pro.
- A PostgreSQL export's header reads "PostgreSQL database dump written by Sequel Plus", and the PostgreSQL tab's Show Console and Clear Console tooltips say Sequel Plus.
- The MySQL tab's Show Console and Clear Console tooltips say Sequel Plus too.

### PostgreSQL: filter on several columns at once, as in MySQL
- The **Content** view's filter is now made of rows, as a MySQL tab's: each row has a column, a comparison and a value, with **−** to remove it and **+** to add one under it. Under the rows, **Reset** (⌘⎋) clears them and **Filter** applies them (so does ↩ in a value).
- As in MySQL, with no rows the bar shows only **Add Filter**; it adds a row, and **Filter** then takes its place. A table opens with no rows; showing the filter with its toggle starts you with one empty row.
- Every row must match (they're joined with AND). A row with no value is left out, except **IS NULL** and **IS NOT NULL**, which take none; with no complete row the table shows unfiltered. Values are still sent to the server as parameters, never written into the SQL.
- The rows take as much room as they need, up to a third of the view; past that they scroll. Removing the last row, or Reset, empties the rows (only Add Filter shows) and shows the table unfiltered again.
- What you type applies only when you press Filter or ↩: paging, sorting and refreshing keep the filter last applied. Hiding the filter shows the table unfiltered but keeps your rows; showing it again brings them back without running them.
- The foreign key arrow, and opening the rows a key points to, fill the filter with that one condition, as before.

### PostgreSQL: idle connections stay up, and reconnect as MySQL's do
- A PostgreSQL tab left alone for a while could be dropped silently by a router, firewall, VPN or cloud load balancer: the next action (say, opening Content) then waited about 2 minutes and failed with "SSL error: unexpected eof while reading". PostgreSQL connections now send TCP keep-alives as set in **Preferences ▸ Network ▸ Keep connection alive** (every 60 seconds by default), as MySQL connections do; before, the first one waited for macOS's default of 2 hours.
- Before a load after 30 seconds unused, the tab checks its connection (giving up after 10 seconds instead of 2 minutes). A dropped connection is reconnected by itself, reopening the SSH tunnel first when it went down too, and the load then runs. The Console notes the reconnect.
- If that fails, a sheet as MySQL's: "The connection to the PostgreSQL server was lost", with the reason, **Reconnect** (try again) and **Disconnect** (close the tab). If the lost session had a transaction open, the sheet comes first and says its changes were rolled back, so nothing is reconnected behind your back.
- A statement that fails because the connection dropped while it ran is not run again (it might already have changed data); the next action reconnects.

### PostgreSQL: editing a very large value no longer hangs the app
- In the **Content** view, starting to edit a cell holding a very large value (a few MB of text) left the app not responding: the in-cell editor lays the whole value out as one line. A value over 10,000 characters now opens in the field editor sheet instead, as in the Query results; shorter values still edit in the cell.
- What you type in the PostgreSQL field editor sheet is now always what **OK** saves. Before, the sheet could return the value as it was opened, dropping your edit.

### MySQL: the Content filter's rows show again
- In a MySQL tab's **Content** view, once the filter had been hidden (by the **Filter** toggle, or by opening a table with it off), showing it again put its rows under the bar holding **Reset**, **Add Filter** and **Filter**, so you couldn't see or edit them. The rows now sit above that bar every time, however often the filter is hidden and shown.

### Signing: an Apple Development certificate
- Sequel Plus is now signed with an Apple Development certificate (team 7328H73WPC) instead of the self-signed "Sequel Plus Signing" certificate. macOS then ties saved passwords' Keychain access to the team, not to the certificate, so new builds stop asking for the login keychain password.
- The first time 2.0.5 opens, macOS may ask once more for each saved password, because the signature changed. Choose **Always Allow**; later updates shouldn't ask again.
- The app is still not notarized, so a downloaded copy still shows the usual warning for an app from an unidentified developer the first time it opens.

## Sequel Plus 2.0.4

Upgrading from 2.0.3.

- Version **2.0.4**.

### PostgreSQL: change owners from Table Info, and with a schema or database
- **Table Info ▸ Owner** is now a pop-up when you're allowed to change the table's owner: as a superuser, or as a user with the owning role's privileges and USAGE on the schema. It lists only the roles the server will accept: any role for a superuser; otherwise the roles you can switch to (are a member of; from PostgreSQL 16, may SET ROLE to) that also have CREATE on the table's schema, which the new owner needs. On PostgreSQL 14+ the list also offers `pg_database_owner`, so the table belongs to whoever owns the database (as `public` does from PostgreSQL 15), under the same rules: a database's owner can give it to `pg_database_owner` in `public`. A cloud service's main user (Amazon RDS, Cloud SQL, Azure), which isn't a real superuser, is also offered the roles it can grant itself (CREATEROLE before PostgreSQL 16, ADMIN OPTION from 16), such as the users it created, and can change tables those users own. Whatever the change needs that you're allowed to grant (membership in the old or new owner, CREATE on the schema for the new owner) is granted just for the change and revoked straight after, in the same transaction. The current owner is always listed. Choosing one runs `ALTER … OWNER TO`; the indexes and the serial or identity sequences follow the table. Without that right, Owner stays plain text.
- **Edit Schema** (the pencil by the schema pop-up) has a new checkbox, on by default: **Change the owner of its tables, views and sequences too**. Saving then gives the schema's tables (partitioned and foreign too), views, materialized views and sequences the new owner along with the schema.
- **Database ▸ Alter Database…** has the same kind of checkbox, on by default: **Change the owner of its schemas, tables, views and sequences too**. A new owner then goes to every schema in the database and everything in them as well. System schemas are left alone, and so is a schema owned by `pg_database_owner` (`public` from PostgreSQL 15), which already follows the database's owner.
- Objects that belong to an extension keep their owner. The whole change runs in one transaction: if any object can't be changed (for example, your role isn't allowed to), nothing is changed and the server's message is shown.

### PostgreSQL: choose who owns a transfer's copy
- The **Transfer** sheet has a new **Owner** pop-up, below the mode. It lists the target server's roles once the To: connection is open, with the user that connection logs in as selected, which is the default and works as before. A superuser is offered every role (and `pg_database_owner` on PostgreSQL 14+). Anyone else is offered the roles they can switch to (are a member of; from PostgreSQL 16, may SET ROLE to) and the roles they can grant themselves: with CREATEROLE before PostgreSQL 16, or ADMIN OPTION from 16. That covers a cloud service's main user (Amazon RDS, Cloud SQL, Azure), which isn't a real superuser but can manage the users it created.
- With another role chosen, the copy is still created by the login user. Then, just before the commit and in the same transaction, everything the transfer created is given to that role with `ALTER … OWNER TO`: schemas, tables (partitions too), views, materialized views, standalone sequences, functions, procedures, aggregates, types and domains. Indexes and a column's sequences follow their table. Objects that were already on the target keep their owner, and so do an extension's own objects.
- PostgreSQL only lets a user who isn't a superuser give objects to a role it can switch to, and the new owner needs CREATE on a schema that was already there (such as `public` from PostgreSQL 15). When either is missing and you're allowed to grant it, the transfer grants it (`GRANT <role> TO CURRENT_USER`, `GRANT CREATE ON SCHEMA …`) just for the owner change and revokes it straight after, in the same transaction. Afterwards roles and privileges are as they were.
- Giving a schema away means your login no longer has access to it unless it has been granted some. Grant your login access afterwards if it still needs to read the copy.
- If the server refuses the new owner (for example, the role no longer exists, or isn't one you may give objects to), the whole transfer fails and the target is left unchanged.
- The note under it, and the completion message, name the owner.

### Signing: the Keychain stops asking after every update
- Sequel Plus is now signed with its own certificate, "Sequel Plus Signing", instead of ad-hoc. macOS remembers an app's Keychain access by its signature. An ad-hoc signature changed with every build, so each new version had to ask again for every saved password. The new signature stays the same from version to version.
- The first time 2.0.4 opens, macOS asks once more for each saved password, because the signature changed. Choose **Always Allow**; later updates won't ask again.
- The certificate is self-signed, so a downloaded copy still shows the usual warning for an app from an unidentified developer.
- The app's executable is now named `Sequel Plus` (it was `Sequel Pro`).

## Sequel Plus 2.0.3

Upgrading from 2.0.2.

- Version **2.0.3**.

### Check for Updates
Sequel Plus now checks GitHub for newer releases. **Sequel Plus ▸ Check for Updates…** (and **Check Now** in Preferences ▸ Auto Update) asks for the latest release of github.com/JackXiao2017/sequel-plus. If it's newer than the running version, a dialog shows its version and release notes:
- **Download** opens the release's zip in your browser. Unzip it and replace the app in Applications; the app doesn't install anything itself.
- **Remind Me Later** closes the dialog, and **Skip This Version** stops automatic checks from offering that version again.
- When you check yourself, it also says when you're up to date, or why the check failed (offline, GitHub busy, no release found).
- Automatic checks are on by default, once a day; Preferences ▸ Auto Update turns them off or sets them hourly, daily or weekly. They only show something when there's a new version.
- Pre-releases and drafts are never offered. A release is found by its tag (e.g. `2.0.4`, or `v2.0.4`) and its `.zip` asset.
- The old Sparkle updater (Sequel Pro's feed) stays switched off, and "Send anonymous system information" is gone from Preferences.

### New Folder and New Favorite on a folder's right-click menu
Right-clicking a folder in the favorites list now offers **New Folder** and **New Favorite** at the top of the menu. Both add the new item inside that folder and start editing its name, as the + and folder buttons below the list do with the folder selected. They don't appear when you right-click a favorite or an empty part of the list.

### "Loading users…" before the User Manager, and a MySQL 8 fix
Clicking **Users** now shows a small **Loading users…** sheet with a spinner while the user list is fetched, instead of a window that seems frozen. It has a **Cancel** button.
- **MySQL:** the sheet appears at once. The access check runs in the background, and the sheet stays up until the User Manager replaces it.
- **PostgreSQL:** the Users sheet opens its own connection (possibly through SSH) and reads the roles. If that takes more than 0.3 seconds, the loading sheet appears; an SSH password prompt goes on top of it.
- **MySQL 8:** the User Manager could fail to open at all when a user had privileges on a single database. It stopped at the "create temporary tables" privilege, which it stored under a name the app didn't recognise. Database privileges are now read correctly, and a privilege column the app doesn't know about is skipped instead of stopping it.

### Users toolbar button
The toolbar's **Users** button now sits right after **Transfer**, with the other buttons, and has a new icon: two people in black, the one behind lighter, like the Transfer icon (white in Dark Mode). It no longer sits in a round button background.
- A toolbar you set up before gets Users after Transfer once (added if it wasn't there, moved if it was on the right). If you remove or move it afterwards with Customize Toolbar, that sticks.

### Foreign key links in Content (PostgreSQL)
In the Content view, a column that is a foreign key now shows a small arrow after each value, as MySQL's Content view does. Click it to open the table the key points to, showing just the matching row.
- The other table is selected in the left panel (switching schema when it's in another one) and its filter bar is shown holding the filter (for example `id = 2`), so you can change or clear it. Clearing it shows every row again.
- A key into the same table (such as `parent_id`) filters this table. A key over several columns follows its first column.
- There's no arrow on NULL values, on the row being edited, or on a new row that isn't saved yet.
- Following a link is a place in History, so Back returns to the table you came from.

### Filters in Transfer's To: and Database: menus (PostgreSQL)
A **Filter** field beside each of the Transfer sheet's **To:** and **Database:** menus narrows that menu to the names containing what you type (upper or lower case, with or without accents).
- When you pause typing (half a second), the menu opens showing the matches; choose one, or press Esc to type more. It doesn't open when nothing matches.
- A connection or database the filter leaves out is unset: the connection is closed and its databases cleared, or the database is no longer chosen, and **Transfer** stays disabled until you choose one the menu lists. Clearing the filter doesn't choose again, and typing never opens a connection.
- **New Database…** always stays in the Database: menu, and the database filter also applies to the databases of another connection you choose. A database you make with New Database… clears the database filter and is chosen.

### Transfer for MySQL
The toolbar's **Transfer** button now works on MySQL tabs too: it copies this tab's database, or some of its tables, to a database of another MySQL favorite. The sheet is the same as PostgreSQL's: **Whole database** or **Selected tables**, the **To:** and **Database:** menus with their filters and **New Database…**, **Empty the target database first** (confirmed by typing its name) or **Overwrite tables that already exist on the target**, and the task list.
- The source is read in one consistent snapshot and its rows are sent in batches of multi-row INSERTs.
- **Your target is safe until the very end.** MySQL can't undo table changes the way PostgreSQL rolls back a transaction, so the tables are first copied into the target under temporary names while the real ones stay untouched. Only once every table has been copied are they swapped in, all at once. A failure or cancel before then leaves the target exactly as it was.
- After the swap, foreign keys, CHECK constraints, views (in the order they depend on each other), triggers, routines and events are created. If one of them can't be, the sheet lists which.
- Definers aren't copied: views, routines, triggers and events are created with the To: connection's user as their definer, and the sheet says so. Selected tables bring their triggers; views, routines and events come with the whole database.

### Faster Transfer, especially over a network (PostgreSQL)
- **Read** no longer asks the source about each table one at a time. It used to send about 13 queries per table before any data, and over a network each query waits a round trip, so a database with 1,000 tables spent minutes just waiting. It now reads every table's definition, columns, constraints, indexes and triggers in a few queries for all of them (about 55 queries in all, however many tables), and the sequences' values a few hundred at a time.
- The target gets the structure's statements a few hundred at a time instead of one round trip each.
- Reading the source and writing to the target now run at the same time: the target starts loading while the source is still being read, so a transfer takes about as long as the slower of the two instead of both added together. In the task list, **Read** keeps running beside the other steps until the source has been read whole.
- Nothing else changes: the source is still read in one consistent snapshot, the target is still written in one transaction, and if either side fails or you cancel, the target is left unchanged. If reading the source fails, the **Read** step is marked as the one that failed.

### Transfer shows its steps as a task list (PostgreSQL)
While a transfer runs, its sheet lists eight steps:
1. **Connect to the source and the target**
2. **Check the source and the target**
3. **Read** the source database
4. **Empty** the target (in Overwrite mode: **Drop what will be replaced**)
5. **Create the structure**: schemas, types, functions, tables, views
6. **Write the data**
7. **Create indexes, foreign keys and triggers**
8. **Commit**

- Each step shows a spinner while it runs, a green check when it's done, and a red cross if it fails; the steps after a failure are marked as not run.
- Under the running step, a line says what it's doing, with a count, for example *Reading table 3 of 12: orders*, *1 of 2: DROP SCHEMA IF EXISTS "old", public CASCADE*, *14 of 85: CREATE TABLE public.orders* or *Table 3 of 12: public.orders — 12,000 of 50,000 rows*. The bar under the list is that step's.
- A finished step keeps a line saying what it did: how many objects there are to copy, how many tables and rows were read, which schemas and extensions were dropped (or which objects will be replaced), how many statements ran, how many rows were written.
- Before, reading the source's structure and the whole load showed only *Checking the target…* and *Writing to …*.
- When it ends, the sheet stays open with the result: **Transfer complete** and what was copied, or why it failed (the target is left unchanged), next to the step that failed and what it was doing. Click **Close** when you're done. This replaces the separate message shown before. Cancel still closes the sheet straight away.

### Transfer says who owns the copy (PostgreSQL)
Transfer doesn't copy owners or privileges, and the sheet now says so under the mode choice. Everything the transfer creates is owned by the user the **To:** connection logs in as, and the note names that user. Grants for other roles need to be made again afterwards. The **Transfer complete** message ends with the same information.

### Transfer moved beside Query in the toolbar
The toolbar's **Transfer** button now comes right after **Query** instead of after **Users**. A toolbar you already have is updated once when a window opens. After that, wherever you put Transfer with Customize Toolbar stays, and if you removed it, it isn't added back.

### Fixed: crash after the app sat open
The app could quit by itself after being left open with no activity: when the screen woke from sleep, or a display was connected or disconnected, a window showing the connection screen crashed the app. The connection details' layout ran again for every view it resized, and once the scroll bar started appearing and disappearing it never stopped. It now settles.

### Fixed: editing after a column is dragged (MySQL)
In a MySQL table's Content, or a query's results, dragging a column to another position could make editing act on the wrong column:
- Typing in a cell could be checked against another column's type: the key was dropped and the edit cancelled, or the pop-up sheet opened for a plain single-line value.
- Editing a long value in place could start from its shortened 150-character preview rather than the whole value.
- The hexadecimal check for binary columns, and the check of which row an edit of a view or a query result will update, looked at the wrong column.

Editing now always acts on the column being edited, wherever it is in the grid.

## Sequel Plus 2.0.2

Upgrading from 2.0.1.

- Version **2.0.2**.

### Reduce Storage in the table list (MySQL and PostgreSQL)
Rows deleted with `DELETE` (or replaced by `UPDATE`) leave their space inside the table: the database keeps it for new rows rather than giving it back to the disk. Reduce Storage gives it back.

- Two items in the table list's right-click and gear menus, after **Truncate Table**:
  - **Reduce Storage…** for the selected tables (one or more, not views).
  - **Reduce Storage of All Tables…** for every table of the database (MySQL) or of the schema shown (PostgreSQL), whatever is selected.
- It asks first, saying what happens and what it costs. It runs in the background with **Cancel**, which stops it on the server. Afterwards it shows each table's size before and after, e.g. "orders: 5 MB → 304 kB" (for several tables, the total first), and the table sizes shown are read again.
- For the selected tables, the first problem stops it. For all tables, a table that can't be done is listed as skipped, with the reason, and the others are done.

**PostgreSQL:** `VACUUM (FULL, ANALYZE)` on each table: it is rewritten without the unused space and its statistics are updated. No rows change. The table is locked while it is rewritten, so nothing can read or write it until it is done, and the rewrite needs free disk space about the size of the table.
- It isn't run, and says why, when a transaction is open on the tab's connection (VACUUM can't run inside one).
- You must own the table (or, from PostgreSQL 17, have MAINTAIN on it); the server would otherwise skip it with only a warning. For the selected tables nothing is changed then; for all tables those tables are skipped.
- If a table's lock can't be had within 5 seconds, it stops with the server's message.

**MySQL:** `OPTIMIZE TABLE` on each table. An InnoDB table is rebuilt ("recreate + analyze"); it stays readable and writable except briefly at the start and end, and needs free disk space about its size. The space goes back to the disk when the table has its own file (`innodb_file_per_table`, the default); otherwise it stays in the shared tablespace for new rows. MyISAM tables are locked while they are optimized.
- Sizes are data plus indexes from `information_schema.TABLES`, read fresh for the run (MySQL 8 otherwise caches them).
- A table MySQL reports an error for (for example, no rights on it) stops the selected tables' run, or is skipped for all tables.
- Like MySQL's Truncate, it commits a transaction open on the connection.

## Sequel Plus 2.0.1

Upgrading from 2.0.0.

### Table list shows table sizes
- Each table in the table list shows its size after its name, aligned right in a lighter color. A long name is shortened with "…" before the size.
- The size matches a figure in the Table Information pane:
  - **MySQL:** "size:", the table's data without its indexes (`DATA_LENGTH` from `information_schema.TABLES`). MySQL 8 may cache these figures, so a size can lag behind recent changes, as in Table Information.
  - **PostgreSQL:** "total size:", the table's data, TOAST and indexes (`pg_total_relation_size`).
- Sizes move up a unit at 1024 of the smaller one. From 1024 MB they are shown in GB with one decimal, "1.5 GiB" (MySQL) or "1.5 GB" (PostgreSQL), and from 1024 GB in TB.

### PostgreSQL: sizes written in kB from 1 kB
- PostgreSQL's own size format (`pg_size_pretty`) stays in bytes up to 10 kB and in MB up to 10 GB, so a one-page table showed as "8192 bytes". The table list and Table Info (size, index size and total size, in both the Table Info tab and the sidebar's info pane) now write sizes themselves:
  - under 1 kB in bytes ("0 bytes");
  - then whole kB and MB up to 1023 ("8 kB", "17 MB");
  - from 1024 MB, GB with one decimal ("1.5 GB"), and from 1024 GB, TB.
- Views, procedures, functions and sequences show no size. In PostgreSQL a partitioned table shows none either; each partition shows its own.
- Sizes are read when the list loads or is refreshed. If the server doesn't allow reading them, the list shows names only, as before.

### Filter for the favorites list
- A **Filter** field above the connection screen's favorites list. As you type, the list shows only the MySQL and PostgreSQL favorites whose name or host contains the text (ignoring case and accents), with the groups they are in expanded. Typing a group's name shows everything in that group.
- The selected favorite stays in the list while filtering, and the form keeps what it shows. Quick Connect is always shown.
- Clearing the field shows the whole list again, with groups expanded or collapsed as you left them.
- While filtering, favorites can't be dragged to new places. Adding a favorite or group clears the filter, so the new item is visible.

### PostgreSQL: adding a row to a table with a required column
- **Fixed:** in Content, **Add row** (+) on a table with a NOT NULL column that has no default failed at once ("null value in column … violates not-null constraint"). It inserted the row before you could type anything.
- On such a table the new row is now added in the grid only, as MySQL does, and editing starts in the first required column. The row is inserted when you leave it: Return, selecting another row, adding another row, refreshing, sorting, filtering or changing page. Only the values you typed are sent; the other columns get their defaults.
- If the insert fails (e.g. a required value is still missing), the error is shown and the row stays, with what you typed, so you can finish it. Deleting the new row (−) just removes it, with nothing sent to the server.
- Tables without a required column work as before: the row is inserted at once with every column's default.

### PostgreSQL: Truncate can restart identity
- The **Truncate Table** question has a **Restart identity** checkbox, off by default. Checked, the truncate also resets the counters of the tables' serial and identity columns (`TRUNCATE … RESTART IDENTITY`), so new rows are numbered from the start again. Unchecked, numbering carries on, as before.

### PostgreSQL: the table information pane shows every line
- The **TABLE INFORMATION** pane under the table list is now tall enough for all its lines: type, owner, rows, size, index size, total size and comment. It was fixed at MySQL's 166 pt, which cut off **total size** and **comment**.

### Query's run button shows its whole title (MySQL and PostgreSQL)
- The run button above the results (**Run Current**, **Run Previous**, **Run Selection**, **Run All**) shows its full title, centred. It was cut off ("Run Curre…") because the button kept room for the menu's ⌘R and ⌥⌘R shortcuts.

### PostgreSQL: Add Database and Refresh Databases in the database selector
- The toolbar's database selector is laid out as MySQL's: **Choose Database...**, then **Add Database...** and **Refresh Databases**, then the databases.
  - **Add Database...** asks for the name, creates the database and switches to it, as Database ▸ Add Database… does.
  - **Refresh Databases** reads the list again.
  - Choosing any of these keeps the tab in its database, which the selector shows again.

### Databases in the database selector (MySQL and PostgreSQL)
- **Show all databases**, a new checkbox under the Database field in the connection editor, for MySQL and PostgreSQL, on every connection tab. It is on by default, and for favorites saved before it.
  - **On:** the toolbar's database selector lists every database you can use, as before.
  - **Off:** it lists only the connection's database (MySQL also lists the database in use, after a `USE`). The Database field must then be filled: Connect, Test Connection, Save Changes and Add to Favorites ask for it, and its placeholder says "required".
  - Clicking it is an edit of the connection, like typing in a field: Save Changes, Add to Favorites and Test Connection appear.
  - It is saved with the favorite, and is on for Quick Connect.
- PostgreSQL: the database selector, and Transfer's database lists, now leave out databases you have no CONNECT privilege on, whether granted directly, through a role, or through PUBLIC. Superusers still see every database. (MySQL's list already shows only databases you have a privilege on.)

### PostgreSQL: TABLES expanded in the sidebar
- The sidebar's **TABLES** is now expanded in a new connection tab, and after choosing another database or schema or refreshing. Views, Sequences and Extensions still start collapsed.
- After choosing a database or schema, or refreshing, the other sections keep the state you left them in.

### PostgreSQL: copying rows, and a right-click menu in the grids
- **Right-click menu**, as MySQL's, in Content's grid and in Query's results. Right-clicking a row selects it first.
  - **Content:** Copy, Copy with Column Names, Copy as SQL INSERT, Add New Row, Duplicate Row and Delete Row. The row items are enabled as the bottom bar's buttons are: Duplicate Row needs exactly one selected row.
  - **Query results:** Copy, Copy with Column Names and Copy as SQL INSERT.
- **Edit ▸ Copy** (⌘C) and **Copy with Column Names** (⌥⌘C) copy the selected rows as tab-separated text, as in MySQL. A line per row, with the column names' line first for Copy with Column Names. NULL is shown as the NULL placeholder from Preferences, and line breaks and tabs inside a value become ↵ and ⇥. Query results copy whole values. There is no paste.
- **Edit ▸ Copy as SQL INSERT** (⌃⌥⌘C) now works in Content's grid and in Query's results, as in MySQL. It copies the selected rows as one INSERT statement, with a VALUES line per row:
  ```
  INSERT INTO "public"."items" ("id", "name")
  VALUES
  	('1', 'first'),
  	('2', NULL);
  ```
  - Columns are in the order shown, with names in double quotes. Values are quoted text, which PostgreSQL converts to each column's type; NULL stays NULL.
  - **Content:** the rows go into the table being shown. Generated columns are left out, since PostgreSQL refuses values for them.
  - **Query results:** whole values are copied, not the shortened ones shown in the grid. The rows go into the table every column comes from, or `<table>` when they come from several tables or from none, as in MySQL.

### App
- Version **2.0.1**.

## Sequel Plus 2.0.0

Upgrading from 2.0.0-RC4.

### Separate from Sequel Pro
- Sequel Plus has its own app ID, `com.sequelplus.SequelPlus`, so its settings are kept apart from Sequel Pro's.
- Its data (favorites, query history, bundles, themes, saved Query texts) is kept in `~/Library/Application Support/Sequel Plus`.
- Its saved passwords are kept in the keychain as "Sequel Plus : …", "Sequel Plus SSHTunnel : …" and "Sequel Plus (PostgreSQL) : …".
- The first launch copies everything over once:
  - Sequel Pro's settings;
  - its `~/Library/Application Support/Sequel Pro` folder, which includes the data of the RC builds;
  - each saved password, to a new "Sequel Plus" keychain item. macOS asks to allow each one; choose **Always Allow**.
- Sequel Pro's settings, folder and keychain items are only read, never changed. Afterwards the two apps don't share anything.

### New for MySQL and PostgreSQL connections

#### Query editor keeps its SQL
- The Query editor's text is saved for each connection as you type (about a second after you stop), when the tab closes and when the app quits.
- Connecting again fills an empty Query editor with that connection's saved text. Text from an `.spf` file or **Open in New Tab** is never replaced.
- A saved favorite has its own text, kept when the favorite is renamed or edited. A Quick Connect is matched by its host, port and user (and socket or SSH host).
- Emptying the editor deletes the saved text. Two tabs on the same connection share it: the last one saved wins.
- The texts are kept in `~/Library/Application Support/Sequel Plus/Data/Query Scripts/`, one `.sql` file per connection.

### PostgreSQL connections
- **Add Schema** (the **+** after the schema pop-up) also asks for the owner: a pop-up of the server's roles, with the connected user selected.
- A pencil button before the **+** edits the shown schema's owner. **Save** changes it; if the server refuses, its message is shown.
- With the **Database** field empty, a connection opens the `postgres` database. Before, it tried a database named after the user, which often doesn't exist.
- Fixed: a favorite just added with the favorites **+** button, switched to PostgreSQL in the form, moved to Quick Connect. It now becomes a PostgreSQL favorite, stays selected and keeps what was typed. Other saved MySQL favorites still move their details to Quick Connect when switched.

### Favorites
- MySQL and PostgreSQL favorites are now saved together, in one favorites file (`Favorites.plist`). Groups, sorting and drag and drop work the same for both.
- On first launch the PostgreSQL favorites of RC4 are moved into it, each where it was shown. The old `PostgresFavorites.plist` and `PostgresFavoritePlacements.plist` are kept as backups, renamed with `.imported` at the end.
- Favorites export, favorites import and the **Default favorite** pop-up stay MySQL-only.

### App
- Version **2.0.0**.

### Readme
- The readme's logo and screenshot are now in the repository's `images/` folder instead of on Sequel Pro's website:
  - `Sequel-Plus-icon-512.png`, the app icon;
  - `Sequel-Plus.png`, the connection screen with MySQL and PostgreSQL favorites in one list.

### Unchanged
- **MySQL:** connecting to and working with a MySQL server is unchanged. What's new for MySQL is listed above: the Query editor keeps its SQL, and MySQL favorites share `Favorites.plist` and the separate Sequel Plus data and passwords.
- **Your data:** favorites, saved settings, passwords and data are carried over from RC4 (see "Separate from Sequel Pro").
- **Updates:** checking for updates stays off.

## Sequel Plus 2.0.0-RC4

Upgrading from 2.0.0-RC3.

### New for PostgreSQL connections

#### Table list
- A **+** button after the schema pop-up adds a schema: enter its name and it's created in the open database, then shown. If the server refuses (for example, the schema already exists), its message is shown.
- A **Filter** field under the schema pop-up shows only the tables, views, sequences and extensions whose names contain what you type. **Table ▸ Filter Tables** moves the cursor to it.
- **TABLES**, **VIEWS**, **SEQUENCES** and **EXTENSIONS** can be collapsed and expanded. Each heading has its arrow at the front, always shown.
- Every section starts collapsed when a schema opens. Selecting a table from elsewhere (history, Open Table in New Tab) opens its section.

#### Database menu
The Database menu now works for PostgreSQL connections:
- **Go to Database…**, **Refresh Tables**, **Refresh Databases** and **Open Database in New Tab**.
- **Add Database…** creates a database, then opens it.
- **Rename Database…** and **Duplicate Database…** work on the open database.
- **Delete Database…** permanently deletes the open database. You confirm by typing its name.
- **Alter Database…** changes the open database's name, owner and comment.
- **Show Server Variables…** lists the server's settings, with a filter.
- **Show Server Processes…** lists the server's sessions. **Cancel Query** stops a session's running statement and **Kill Connection** ends the session; your own session can't be stopped.
- PostgreSQL won't rename, copy or delete a database while anyone is connected to it. For those three, the window first moves to another database (`postgres` when it can), then makes the change. If another session is connected, the server refuses and its message is shown.
- **Flush Privileges**, **View Using Encoding** and **Shutdown Server** stay disabled: PostgreSQL has nothing equivalent.

#### Structure
- A new bar above the columns list holds an **Owner** pop-up, at its left, that changes the table's owner. It lists the server's roles.
- Fixed: after choosing another table, its columns could stay greyed out, as if they couldn't be edited, until something else redrew the list.

#### Date and time picker
- Editing a `date`, `time`, `timetz`, `timestamp` or `timestamptz` cell in Content or in a Query result opens a picker on the cell: a calendar for the date, a time stepper for the time, and a text field with the value.
- Picking writes the value into the text field; you can still type there (for `infinity`, fractions of a second, another offset, …). **Today** or **Now** fills in the current date or time.
- **Set** doesn't save to the database: it puts the value into the cell, which stays in edit mode. Press Return to save it or Escape to drop it, as with any cell edit. **NULL** (when the column allows it) puts NULL in the cell the same way. **Cancel** or Escape in the picker leaves the cell as it was.
- A value with a time zone keeps its offset, such as `+08:00`.

#### Query editor completion
- After `alias.` the editor suggests the columns of the table or view that alias stands for, as in `FROM orders a`, `JOIN items AS i` or `FROM public.orders o`. Before, it listed every table.
- After a table's name (`orders.`) it suggests that table's columns. After the shown schema's name (`public.`) it suggests its tables and views.
- Plain suggestions also include the columns of every table the current statement names.

### New for MySQL connections

#### Date and time picker
- Double-clicking a `DATE`, `TIME`, `DATETIME` or `TIMESTAMP` cell in Content or in a Custom Query result opens the same picker as for PostgreSQL. `YEAR` cells still edit as text.
- **Set** puts the value into the cell, which stays in edit mode; it is saved the way any cell edit is. **NULL** appears when the column allows NULL.
- Values the picker can't read, such as `0000-00-00` or a `TIME` over 24 hours, stay as they are in the text field.
- A cell that can't be edited (for example a Custom Query row that doesn't match exactly one row) opens no picker and behaves as before. Edit-in-sheet mode still uses the field editor sheet for every cell.

### App
- Version **2.0.0-RC4**.

### Unchanged
- **MySQL:** apart from the date and time picker, no changes to MySQL connections.
- **Your data:** favorites, saved settings and data are kept from RC3.
- **App icon:** the same as RC3.
- **Bundle ID and data folder:** the app keeps the same bundle ID and the same `~/Library/Application Support/Sequel Pro` folder.
- **Updates:** checking for updates stays off.

## Sequel Plus 2.0.0-RC3

Upgrading from 2.0.0-RC2. Every PostgreSQL feature is now available. These buttons, menu items and table list sections were disabled or hidden in RC2.

### New for PostgreSQL connections

#### Transfer
- Copies selected tables, or a whole database, from the current server to another PostgreSQL server. The target is usually a saved favorite and can use its own SSH tunnel.
- You choose one of two modes:
  - **Empty the target database first.** This removes everything inside the target database: all schemas (including `public`), tables, views, functions, types and extensions. You confirm by typing the target database's name. Other databases on that server are never touched.
  - **Overwrite tables that already exist.** Copied tables that already exist on the target are replaced, and the target's other tables are left alone. If replacing a table would break something on the target, such as a view or a foreign key from a table not being copied, Transfer stops before changing anything and lists what's in the way.
- Indexes, constraints, defaults and owned sequences are copied with the tables.

#### Users
- Manages roles the PostgreSQL way: logins and groups in one list. You can add, remove and duplicate roles.
- **General:** name, password, valid-until, connection limit, and the LOGIN, INHERIT, SUPERUSER, CREATEDB, CREATEROLE, REPLICATION and BYPASSRLS attributes.
- **Membership:** the roles this role belongs to (optionally WITH ADMIN OPTION), and the roles that belong to it.
- **Privileges:** pick a database and schema, then grant or revoke per object:
  - databases: CONNECT, CREATE, TEMP
  - schemas: USAGE, CREATE
  - tables: SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  - sequences: USAGE, SELECT
  - functions: EXECUTE
- You can also set default privileges for objects created later in the schema.
- Changes are applied together with **Apply**, as in the MySQL User Manager.

#### Sequences
- The table list shows a **SEQUENCES** section.
- Select a sequence to edit its name, type, start, increment, minimum, maximum, cache, cycle, owning column and comment. Its owner and current value are also shown.
- **Set Value…** sets the current value.
- **Add Sequence** and **Delete Sequence** are in the right-click and gear menus.

#### Extensions
- The table list shows an **EXTENSIONS** section with the extensions installed in the current database.
- You can install one of the server's available extensions, change an installed extension's version, or drop an extension.

#### Table history
- The toolbar's **Back/Forward** buttons and **View ▸ Back/Forward In History** move between the tables and views you've visited, as they do for MySQL. This also works across databases.

#### Create Syntax
- **Show Create Table Syntax…** and **Copy Create Table Syntax** in the table list's right-click and gear menus.

### App
- Version **2.0.0-RC3**.

### Unchanged
- **MySQL:** no changes to MySQL connections.
- **Your data:** favorites, saved settings and data are kept from RC2.
- **Bundle ID and data folder:** the app keeps the same bundle ID and the same `~/Library/Application Support/Sequel Pro` folder.
- **Updates:** checking for updates stays off.

## Sequel Plus 2.0.0-RC2

Upgrading from 2.0.0-RC1.

### New for PostgreSQL connections

These toolbar buttons were already visible in RC1 but disabled. They now work, along with their View menu items and shortcuts.

#### Structure
- See a table's columns, indexes and constraints, and edit them in place with the + and − buttons.
- **Columns:**
  - Add a column with its name, type (with length or precision), default, NOT NULL, identity/serial and comment.
  - Rename a column, change its type, change its default, set or drop NOT NULL, edit its comment, or delete it.
  - If existing data won't convert to the new type, the server's error is shown with a conversion expression (`USING column::newtype`) that you can edit and retry.
- **Indexes and constraints:** add and drop indexes, primary keys, and unique, check and foreign-key constraints.
- **Table:** rename it and edit its comment.
- PostgreSQL can't reorder columns, so there is no drag-to-reorder.

#### Relations
- See a table's foreign keys.
- Add and remove them.

#### Triggers
- See a table's triggers and the functions they call.
- Add and remove triggers.

#### Table Info
- Shows the table's owner, row estimate, table, index and total sizes, its comment, and its CREATE statement.

#### Import and Export
- **File ▸ Export…** exports a database, schemas or selected tables as an SQL dump or as CSV.
  - The SQL dump is generated by Sequel Plus itself, so `pg_dump` is not needed. It works with PostgreSQL 12–18.
  - The table list's **Export** menu and the Query view's **Export Result** (CSV) work too.
- **File ▸ Import…** imports an SQL dump or a CSV file.
  - SQL dumps can be Sequel Plus's own or plain-format `pg_dump` files, including their `COPY … FROM stdin` data.
  - CSV can go into an existing table, with column mapping and the delimiter, quote, header-row and NULL options.
  - Custom, directory and tar `pg_dump` formats aren't supported.

#### Duplicate Table
- **Duplicate Table…** in the table list's right-click menu copies a table, optionally with its contents.
- It already worked in RC1; it is listed here because it is part of this release's feature set.

### App
- The About window shows the app name as **Sequel Plus**.
- When no database is connected, the window and tab title read **Sequel Plus** instead of "Sequel Pro".
- The copyright notice now reads "Copyright 2026-2026 Sequel Plus."
- Version **2.0.0-RC2**.

### Still not available for PostgreSQL in RC2

These buttons and menu items are still shown disabled or hidden:
- Sequences and Extensions in the table list
- Users
- Transfer
- Back/forward table history
- Show/Copy Create Syntax

### Unchanged
- **MySQL:** no changes to MySQL connections.
- **Your data:** favorites, saved settings and data are kept from RC1.
- **Bundle ID and data folder:** the app keeps the same bundle ID and the same `~/Library/Application Support/Sequel Pro` folder.
- **Updates:** checking for updates stays off.
