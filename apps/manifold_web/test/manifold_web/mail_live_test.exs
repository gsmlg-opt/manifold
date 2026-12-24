defmodule ManifoldWeb.MailLiveTest do
  use ManifoldWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias Manifold.Accounts
  alias Manifold.Connectors
  alias Manifold.Connectors.Jobs.SyncAccount
  alias Manifold.Ingest
  alias Manifold.Ingest.ExternalSource
  alias Manifold.Mail
  alias Manifold.Mail.Schema.{MailboxEntry, Message, Thread}
  alias Manifold.Outbound
  alias Manifold.Repo

  setup do
    old_key = Application.get_env(:manifold_connectors, :encryption_key)
    old_transport = Application.get_env(:manifold_connectors, :imap_transport)
    old_fake = Application.get_env(:manifold_connectors, :imap_fake)

    Application.put_env(
      :manifold_connectors,
      :encryption_key,
      Base.encode64(:crypto.strong_rand_bytes(32))
    )

    Application.put_env(:manifold_connectors, :imap_transport, Manifold.Connectors.IMAP.Fake)

    Application.put_env(:manifold_connectors, :imap_fake, %{
      password_expected: "secret",
      messages: [],
      uidvalidity: 1
    })

    on_exit(fn ->
      restore_env(:encryption_key, old_key)
      restore_env(:imap_transport, old_transport)
      restore_env(:imap_fake, old_fake)
    end)

    :ok
  end

  test "empty state primary cta goes to add account", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/")
    assert has_element?(view, "#app-appbar svg[data-icon='ui:mail-stack']")
    assert has_element?(view, ".mail-empty-instance svg[data-icon='ui:mail-add']")
    assert html =~ ~p"/settings/accounts/new"
    assert html =~ "Add account"
    assert html =~ "Connect an email account"
    assert html =~ ~p"/settings/accounts"
  end

  test "Sent navigation is the single projected folder link and excludes outbound activity", %{
    conn: conn
  } do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    sent = Enum.find(folders, &(&1.kind == "sent"))

    projected =
      projected_thread(mailbox, sent.id, "Projected Sent conversation", DateTime.utc_now())

    address = "#{mailbox.local_part}@#{mailbox.domain.normalized_domain}"

    assert {:ok, _method} =
             Connectors.create_smtp_send_method(%{
               account_id: mailbox.id,
               email_address: address,
               host: "smtp.example.test",
               port: 465,
               tls_mode: "tls",
               username: address,
               password: "secret",
               skip_test: true
             })

    assert {:ok, draft} =
             Outbound.create_draft(mailbox.id, %{
               subject: "Outbound activity only",
               text_body: "Not a projected Sent conversation",
               recipients: [%{kind: "to", address: "person@example.net"}]
             })

    assert {:ok, _queued} = Outbound.queue_draft(mailbox.id, draft.id)

    assert {:ok, view, html} = live(conn, "/mail/#{mailbox.id}/folders/#{inbox.id}")
    assert length(Regex.scan(~r/>\s*Sent\s*</, html)) == 1

    sent_path = "/mail/#{mailbox.id}/folders/#{sent.id}"
    activity_path = "/mail/#{mailbox.id}/send-activity"

    assert has_element?(view, "a.folder-link[href='#{sent_path}']", "Sent")

    assert has_element?(
             view,
             "a.folder-link[href='/mail/#{mailbox.id}/drafts'] svg[data-icon='ui:mail-draft']"
           )

    assert has_element?(view, "a.folder-link[href='#{activity_path}']", "Send activity")

    view
    |> element("a.folder-link[href='#{sent_path}']")
    |> render_click()

    assert_redirect(view, sent_path)

    assert {:ok, sent_view, sent_html} = live(recycle(conn), sent_path)
    assert sent_html =~ projected.message.subject
    refute sent_html =~ "Outbound activity only"
    assert has_element?(sent_view, ".conversation-row", "Projected Sent conversation")
  end

  test "folder header shows total count, unread filter, and sync/compose actions", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    now = DateTime.utc_now()

    unread = projected_thread(mailbox, inbox.id, "Unread note", now)
    read = projected_thread(mailbox, inbox.id, "Read note", DateTime.add(now, -20))
    assert {:ok, 1} = Mail.mark_read(mailbox.id, [read.entry.id], true)

    assert {:ok, view, html} = live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")

    assert html =~ ~s(id="sync-button")
    assert html =~ ~s(id="compose-button")
    assert has_element?(view, ".folder-total-count", "2")
    assert has_element?(view, "#unread-filter")
    assert has_element?(view, "#folder-more-actions")
    assert has_element?(view, "#mark-all-read")
    assert has_element?(view, "#unread-filter.folder-header-icon-button")
    assert has_element?(view, "#folder-more-actions .folder-header-icon-button")

    assert_mail_tooltip(
      view,
      "#unread-filter[phx-click='toggle-unread-filter'][aria-pressed='false']",
      "Show unread only",
      "ui:filter"
    )

    assert has_element?(view, "#folder-more-actions", "More actions")
    assert has_element?(view, "#mark-all-read", "Mark all read")

    html =
      view
      |> element("#unread-filter")
      |> render_click()

    assert html =~ "Unread note"
    refute html =~ "Read note"
    assert_patch(view, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}?unread=1")

    assert_mail_tooltip(
      view,
      "#unread-filter[phx-click='toggle-unread-filter'][aria-pressed='true']",
      "Show all messages",
      "ui:filter"
    )

    assert {:ok, _view, filtered} =
             live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}?unread=1")

    assert filtered =~ unread.message.subject
    refute filtered =~ read.message.subject
  end

  test "sync queues job, disables button, and rotates icon until sync_job_changed false", %{
    conn: conn
  } do
    mailbox = mailbox_fixture()

    assert {:ok, method} =
             Connectors.create_imap_account(%{
               account_id: mailbox.id,
               email_address: "inbox@#{mailbox.domain.normalized_domain}",
               host: "imap.example.test",
               port: 993,
               tls_mode: "ssl",
               username: "inbox@#{mailbox.domain.normalized_domain}",
               password: "secret"
             })

    # create_imap_account enqueues an initial sync; clear it so the button is clickable
    complete_sync_jobs!(method.id)

    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    assert {:ok, view, _html} = live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")

    refute has_element?(view, "#sync-button[disabled]")

    html =
      view
      |> element("#sync-button")
      |> render_click()

    assert html =~ "Synchronization queued."
    assert html =~ "is-syncing"
    assert has_element?(view, "#sync-button[disabled]")
    assert Enum.any?(Repo.all(Styx.Job), &(&1.args["external_account_id"] == method.id))

    send(view.pid, {:sync_job_changed, method.id, false})
    html = render(view)
    refute has_element?(view, "#sync-button[disabled]")
    refute html =~ "is-syncing"
  end

  test "sync button starts disabled when an incomplete sync job already exists", %{conn: conn} do
    mailbox = mailbox_fixture()

    assert {:ok, method} =
             Connectors.create_imap_account(%{
               account_id: mailbox.id,
               email_address: "inbox@#{mailbox.domain.normalized_domain}",
               host: "imap.example.test",
               port: 993,
               tls_mode: "ssl",
               username: "inbox@#{mailbox.domain.normalized_domain}",
               password: "secret"
             })

    # Initial create already left an incomplete job; assert mount reflects it
    assert Connectors.sync_job_running?(method.id)

    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    assert {:ok, view, html} = live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")

    assert html =~ "is-syncing"
    assert has_element?(view, "#sync-button[disabled]")
  end

  test "clicking a conversation selects and opens it", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    thread = projected_thread(mailbox, inbox.id, "Open me", DateTime.utc_now())

    assert {:ok, view, _html} = live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")

    render_click(view, "select-conversation", %{
      "thread-id" => thread.thread.id,
      "modifier" => "false"
    })

    assert_patch(
      view,
      ~p"/mail/#{mailbox.id}/folders/#{inbox.id}/threads/#{thread.thread.id}"
    )

    assert has_element?(view, "#conversation-row-#{thread.thread.id}.is-checked")
    assert has_element?(view, "#conversation-row-#{thread.thread.id}.is-selected")

    for {event, label, icon} <- [
          {"reply", "Reply", "ui:reply"},
          {"reply-all", "Reply all", "ui:reply-all"},
          {"forward", "Forward", "ui:forward"}
        ] do
      assert_mail_tooltip(
        view,
        ".message-actions button[phx-click='#{event}'][phx-value-entry-id='#{thread.message.id}']",
        label,
        icon
      )
    end
  end

  test "modifier select toggles without opening", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    a = projected_thread(mailbox, inbox.id, "A", DateTime.utc_now())
    b = projected_thread(mailbox, inbox.id, "B", DateTime.add(DateTime.utc_now(), -10))

    assert {:ok, view, _html} = live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")

    render_click(view, "select-conversation", %{
      "thread-id" => a.thread.id,
      "modifier" => "false"
    })

    render_click(view, "select-conversation", %{
      "thread-id" => b.thread.id,
      "modifier" => "true"
    })

    assert has_element?(view, "#conversation-row-#{a.thread.id}.is-checked")
    assert has_element?(view, "#conversation-row-#{b.thread.id}.is-checked")

    assert_patch(
      view,
      ~p"/mail/#{mailbox.id}/folders/#{inbox.id}/threads/#{a.thread.id}"
    )

    refute has_element?(view, ".mail-reader h2", "B")
  end

  test "bulk toolbar marks selected conversations read", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    a = projected_thread(mailbox, inbox.id, "Bulk A", DateTime.utc_now())
    b = projected_thread(mailbox, inbox.id, "Bulk B", DateTime.add(DateTime.utc_now(), -10))

    assert {:ok, view, _html} = live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")

    render_click(view, "select-conversation", %{
      "thread-id" => a.thread.id,
      "modifier" => "false"
    })

    render_click(view, "select-conversation", %{
      "thread-id" => b.thread.id,
      "modifier" => "true"
    })

    assert has_element?(view, "#bulk-selection-bar")

    view
    |> element("#bulk-mark-read")
    |> render_click()

    refute has_element?(view, "#conversation-row-#{a.thread.id}.is-unread")
    refute has_element?(view, "#conversation-row-#{b.thread.id}.is-unread")
    refute has_element?(view, "#bulk-selection-bar")
  end

  test "bulk trash moves selected conversations and clears open reader", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    a = projected_thread(mailbox, inbox.id, "Trash me", DateTime.utc_now())

    assert {:ok, view, _html} = live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")

    render_click(view, "select-conversation", %{
      "thread-id" => a.thread.id,
      "modifier" => "false"
    })

    view
    |> element("#bulk-trash")
    |> render_click()

    refute has_element?(view, "#conversation-row-#{a.thread.id}")
    refute has_element?(view, ".mail-reader")
    assert_patch(view, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")
  end

  test "mark all read requires modal confirm", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    projected_thread(mailbox, inbox.id, "Unread all", DateTime.utc_now())

    assert {:ok, view, _html} = live(conn, ~p"/mail/#{mailbox.id}/folders/#{inbox.id}")
    assert has_element?(view, "#mark-all-read")
    refute has_element?(view, "#mark-all-read-modal")

    view |> element("#mark-all-read") |> render_click()
    assert has_element?(view, "#mark-all-read-modal")

    view |> element("#confirm-mark-all-read") |> render_click()

    refute has_element?(view, "#mark-all-read-modal")
    refute has_element?(view, ".conversation-row.is-unread")
  end

  test "opening a conversation auto-marks read after timer message", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    thread = projected_thread(mailbox, inbox.id, "Auto read", DateTime.utc_now())

    assert {:ok, view, _html} =
             live(
               conn,
               ~p"/mail/#{mailbox.id}/folders/#{inbox.id}/threads/#{thread.thread.id}"
             )

    assert has_element?(view, "#conversation-row-#{thread.thread.id}.is-unread")

    assert_mail_tooltip(
      view,
      ".message-actions button[phx-click='mark-read'][phx-value-entry-id='#{thread.entry.id}']",
      "Mark read",
      "ui:mail-open"
    )

    send(view.pid, {:auto_mark_read, thread.thread.id})
    _ = render(view)

    refute has_element?(view, "#conversation-row-#{thread.thread.id}.is-unread")
    assert Repo.get!(MailboxEntry, thread.entry.id).read_at

    assert_mail_tooltip(
      view,
      ".message-actions button[phx-click='mark-unread'][phx-value-entry-id='#{thread.entry.id}']",
      "Mark unread",
      "ui:mail"
    )
  end

  test "star actions preserve original outline and solid variants", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    thread = projected_thread(mailbox, inbox.id, "Star me", DateTime.utc_now())

    assert {:ok, view, _html} =
             live(
               conn,
               ~p"/mail/#{mailbox.id}/folders/#{inbox.id}/threads/#{thread.thread.id}"
             )

    star_button =
      ".message-actions button[phx-click='star'][phx-value-entry-id='#{thread.entry.id}']"

    unstar_button =
      ".message-actions button[phx-click='unstar'][phx-value-entry-id='#{thread.entry.id}']"

    row_icon = "#conversation-row-#{thread.thread.id} svg.row-state-icon.starred"

    assert_mail_tooltip(view, star_button, "Star", "ui:star")
    refute has_element?(view, row_icon)

    view |> element(star_button) |> render_click()

    assert Repo.get!(MailboxEntry, thread.entry.id).starred_at
    assert_mail_tooltip(view, unstar_button, "Remove star", "ui:star", "solid")
    assert has_element?(view, "#{row_icon}[data-icon='ui:star'][data-icon-variant='solid']")

    view |> element(unstar_button) |> render_click()

    assert is_nil(Repo.get!(MailboxEntry, thread.entry.id).starred_at)
    assert_mail_tooltip(view, star_button, "Star", "ui:star")
    refute has_element?(view, row_icon)
  end

  test "leaving a conversation before auto-mark keeps it unread", %{conn: conn} do
    mailbox = mailbox_fixture()
    assert {:ok, folders} = Mail.list_folders(mailbox.id)
    inbox = Enum.find(folders, &(&1.kind == "inbox"))
    thread = projected_thread(mailbox, inbox.id, "Stay unread", DateTime.utc_now())

    assert {:ok, view, _html} =
             live(
               conn,
               ~p"/mail/#{mailbox.id}/folders/#{inbox.id}/threads/#{thread.thread.id}"
             )

    view
    |> element(".reader-back")
    |> render_click()

    send(view.pid, {:auto_mark_read, thread.thread.id})
    _ = render(view)

    assert is_nil(Repo.get!(MailboxEntry, thread.entry.id).read_at)
  end

  @tag :inline_body_regression
  @tag :tmp_dir
  test "inline alternatives render HTML while preserving a real text attachment", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    mailbox = mailbox_fixture()

    raw = """
    From: Sender <sender@example.test>
    Subject: Inline alternatives
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary=outer

    --outer
    Content-Type: multipart/alternative; boundary=alternatives

    --alternatives
    Content-Type: text/plain; charset=utf-8
    Content-Disposition: inline

    Readable plain body
    --alternatives
    Content-Type: text/html; charset=utf-8
    Content-Disposition: inline

    <p>Readable HTML body</p>
    --alternatives--
    --outer
    Content-Type: text/plain; name=report.txt
    Content-Disposition: attachment; filename=report.txt

    Downloadable report
    --outer--
    """

    entry = project_raw_message(mailbox, raw, tmp_dir)

    assert {:ok, %{messages: [message]}} = Mail.get_conversation(mailbox.id, entry.thread_id)
    assert message.has_html
    assert message.text_body == "Readable plain body"
    assert [%{id: attachment_id, filename: "report.txt"}] = message.attachments

    assert {:ok, view, _html} =
             live(
               conn,
               ~p"/mail/#{mailbox.id}/folders/#{entry.folder_id}/threads/#{entry.thread_id}"
             )

    body_path = ~p"/mailboxes/#{mailbox.id}/messages/#{message.id}/body"
    assert has_element?(view, ".message-body iframe[src='#{body_path}'][sandbox='allow-popups']")
    refute has_element?(view, ".message-body pre")
    assert has_element?(view, ".attachment-list a", "report.txt")
    refute has_element?(view, ".attachment-list a", "attachment")

    body_conn = get(recycle(conn), body_path)
    assert html_response(body_conn, 200) =~ "<p>Readable HTML body</p>"
    assert Plug.Conn.get_resp_header(body_conn, "content-security-policy") != []

    download_conn =
      get(recycle(conn), ~p"/mailboxes/#{mailbox.id}/attachments/#{attachment_id}")

    assert String.trim(response(download_conn, 200)) == "Downloadable report"
  end

  @tag :inline_body_regression
  @tag :tmp_dir
  test "inline plain text displays escaped markup", %{conn: conn, tmp_dir: tmp_dir} do
    mailbox = mailbox_fixture()

    entry =
      project_raw_message(
        mailbox,
        "Subject: Inline plain\nContent-Type: text/plain; charset=utf-8\nContent-Disposition: inline\n\n<b>Literal text</b> & readable\n",
        tmp_dir
      )

    assert {:ok, view, html} =
             live(
               conn,
               ~p"/mail/#{mailbox.id}/folders/#{entry.folder_id}/threads/#{entry.thread_id}"
             )

    assert has_element?(view, ".message-body pre", "<b>Literal text</b> & readable")
    refute has_element?(view, ".message-body b")
    refute has_element?(view, ".message-body iframe")
    refute has_element?(view, ".attachment-list")
    assert html =~ "&lt;b&gt;Literal text&lt;/b&gt; &amp; readable"
  end

  @tag :inline_body_regression
  @tag :tmp_dir
  test "a genuine text attachment alone keeps the empty-body fallback", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    mailbox = mailbox_fixture()

    entry =
      project_raw_message(
        mailbox,
        "Subject: File only\nContent-Type: text/plain; name=report.txt\nContent-Disposition: attachment; filename=report.txt\n\nFile content\n",
        tmp_dir
      )

    assert {:ok, view, _html} =
             live(
               conn,
               ~p"/mail/#{mailbox.id}/folders/#{entry.folder_id}/threads/#{entry.thread_id}"
             )

    assert has_element?(view, ".message-body pre", "(No readable body)")
    refute has_element?(view, ".message-body iframe")
    assert has_element?(view, ".attachment-list a", "report.txt")
  end

  defp project_raw_message(mailbox, raw, tmp_dir) do
    for {key, directory} <- [spool_dir: "spool", raw_store_dir: "raw", blob_store_dir: "blobs"] do
      previous = Application.fetch_env!(:manifold_storage, key)
      Application.put_env(:manifold_storage, key, Path.join(tmp_dir, directory))
      on_exit(fn -> Application.put_env(:manifold_storage, key, previous) end)
    end

    raw = String.replace(raw, "\n", "\r\n")

    source = %ExternalSource{
      provider: "gmail",
      account_id: Ecto.UUID.generate(),
      external_message_id: Ecto.UUID.generate(),
      mailbox_id: mailbox.id,
      storage_domain_id: mailbox.domain_id,
      recipient_address: "inbox@#{mailbox.domain.normalized_domain}",
      received_at: DateTime.utc_now(),
      ingest_id: Ecto.UUID.generate()
    }

    assert {:ok, receipt} = Ingest.import_external(raw, source)
    assert :ok = Ingest.archive_delivery(receipt.inbound_delivery_id)
    assert :ok = Ingest.evaluate_security(receipt.inbound_delivery_id)
    assert :ok = Ingest.project_delivery(receipt.inbound_delivery_id)

    Repo.get_by!(MailboxEntry, inbound_delivery_id: receipt.inbound_delivery_id)
  end

  defp assert_mail_tooltip(view, selector, label, icon, variant \\ "outline") do
    html = view |> render() |> LazyHTML.from_document()
    trigger = LazyHTML.query(html, selector)
    assert [tooltip_id] = LazyHTML.attribute(trigger, "aria-describedby")
    assert LazyHTML.attribute(trigger, "aria-label") == [label]
    assert LazyHTML.attribute(trigger, "interestfor") == [tooltip_id]
    assert LazyHTML.attribute(trigger, "title") == [label]
    assert LazyHTML.attribute(trigger, "style") == ["anchor-name: --anchor-#{tooltip_id}"]
    assert Enum.count(LazyHTML.query(trigger, "svg[aria-hidden='true']")) == 1

    assert Enum.count(
             LazyHTML.query(
               trigger,
               "svg[data-icon='#{icon}'][data-icon-variant='#{variant}'][focusable='false']"
             )
           ) == 1

    assert Enum.empty?(LazyHTML.query(html, "[data-icon-missing], [data-icon-provider]"))

    tooltip =
      LazyHTML.query(
        html,
        "span##{tooltip_id}.tooltip.tooltip-bottom[role='tooltip'][popover='hint']"
      )

    assert String.trim(LazyHTML.text(tooltip)) == label
    assert LazyHTML.attribute(tooltip, "style") == ["position-anchor: --anchor-#{tooltip_id}"]
  end

  defp mailbox_fixture do
    suffix = System.unique_integer([:positive])
    {:ok, domain} = Accounts.create_domain(%{name: "mailui#{suffix}.test"})

    {:ok, mailbox} =
      Accounts.create_account(domain, %{local_part: "inbox", name: "Local Inbox"})

    %{mailbox | domain: domain}
  end

  defp projected_thread(mailbox, folder_id, subject, sent_at) do
    now = DateTime.utc_now()
    delivery_id = Ecto.UUID.generate()

    Repo.insert_all("inbound_deliveries", [
      %{
        id: Ecto.UUID.dump!(delivery_id),
        ingest_id: Ecto.UUID.generate(),
        storage_domain_id: Ecto.UUID.dump!(mailbox.domain_id),
        peer_ip: "127.0.0.1",
        envelope_from: "sender@example.test",
        received_at: now,
        raw_size: 1,
        raw_sha256: String.duplicate("0", 64),
        spool_bundle_path: "/removed",
        raw_storage_state: "archived",
        processing_state: "processed",
        inserted_at: now,
        updated_at: now
      }
    ])

    thread =
      %Thread{}
      |> Thread.changeset(%{
        mailbox_id: mailbox.id,
        subject_summary: subject,
        last_message_at: sent_at,
        message_count: 1
      })
      |> Repo.insert!()

    message =
      %Message{}
      |> Message.changeset(%{
        inbound_delivery_id: delivery_id,
        rfc_message_id: "<#{delivery_id}@example.test>",
        subject: subject,
        sender_name: "Sender",
        sender_address: "sender@example.test",
        sent_at: sent_at,
        text_body: "Body for #{subject}",
        sanitized_html: "<p>Body for #{subject}</p>",
        parser_version: 1,
        sanitizer_version: 1,
        parse_state: "parsed"
      })
      |> Repo.insert!()

    entry =
      %MailboxEntry{}
      |> MailboxEntry.changeset(%{
        mailbox_id: mailbox.id,
        inbound_delivery_id: delivery_id,
        message_id: message.id,
        folder_id: folder_id,
        thread_id: thread.id,
        original_recipient: "inbox@#{mailbox.domain.normalized_domain}",
        quarantined: false
      })
      |> Repo.insert!()

    %{thread: thread, message: message, entry: entry}
  end

  defp complete_sync_jobs!(account_id) do
    {count, _} =
      Styx.Job
      |> where([job], job.worker == ^inspect(SyncAccount))
      |> where(
        [job],
        fragment("?->>'external_account_id' = ?", job.args, ^account_id)
      )
      |> Repo.update_all(set: [state: "completed"])

    assert count >= 1
  end

  defp restore_env(key, nil), do: Application.delete_env(:manifold_connectors, key)
  defp restore_env(key, value), do: Application.put_env(:manifold_connectors, key, value)
end
