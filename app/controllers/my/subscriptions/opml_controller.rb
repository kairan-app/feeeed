class My::Subscriptions::OpmlController < MyController
  def show
    xml = OpmlExporter.export(current_user)
    filename = "rururu-subscriptions-#{Date.current.strftime('%Y%m%d')}.opml"

    send_data xml,
      filename: filename,
      type: "text/x-opml; charset=utf-8",
      disposition: "attachment"
  end
end
