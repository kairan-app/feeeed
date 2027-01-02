class Channel < ApplicationRecord
  include Rails.application.routes.url_helpers
  include Stripable
  include EmptyStringsAreAlignedToNil
  include UrlHttpValidator

  has_many :items, dependent: :destroy
  has_many :ownerships, dependent: :destroy
  has_many :owners, through: :ownerships, source: :user
  has_many :subscriptions, dependent: :destroy
  has_many :subscribers, through: :subscriptions, source: :user
  has_many :channel_groupings, dependent: :destroy
  has_many :groups, through: :channel_groupings, source: :channel_group
  has_one :stopper, class_name: "ChannelStopper", dependent: :destroy
  has_many :fixed_schedules, class_name: "ChannelFixedSchedule", dependent: :destroy

  validates :title, presence: true, length: { maximum: 256 }
  validates :description, length: { maximum: 1400 }
  validates :feed_url, presence: true, uniqueness: true
  validates_url_http_format_of :feed_url, :site_url, :image_url

  strip_before_save :title, :description
  empty_strings_are_aligned_to_nil :description, :site_url, :image_url
  after_commit :notify_channel_change, on: %i[ create update ]
  after_create_commit { ChannelItemsUpdaterJob.perform_later(channel_id: self.id, mode: :all) }

  scope :not_stopped, -> { where.missing(:stopper) }
  scope :scheduled_for_current_hour, -> {
    joins(:fixed_schedules)
      .merge(ChannelFixedSchedule.for_current_hour)
      .distinct
  }
  scope :needs_check_now, -> {
    # 通常の間隔ベースのチェック
    interval_check = where(last_items_checked_at: nil)
      .or(where("last_items_checked_at < NOW() - ((check_interval_hours || ' hours')::interval - interval '10 minutes')"))

    # スケジュールベースのチェック（現在の時間帯に設定されているもの）
    schedule_check = scheduled_for_current_hour

    # 両方をORで結合（重複は自動的に排除される）
    where(id: interval_check).or(where(id: schedule_check))
  }
  scope :by_check_priority, -> {
    order(:check_interval_hours, :last_items_checked_at)
  }

  # トップページ用のスコープ
  scope :recent, -> { order(id: :desc) }
  # 全itemsを集約せず、channelごとにindexの先頭1件だけを見て最新itemを特定する
  scope :with_recent_activity, -> {
    select("channels.*, latest_item.max_item_id")
      .joins(<<~SQL.squish)
        JOIN LATERAL (
          SELECT MAX(items.id) AS max_item_id FROM items WHERE items.channel_id = channels.id
        ) latest_item ON latest_item.max_item_id IS NOT NULL
      SQL
      .order("latest_item.max_item_id DESC")
  }

  class << self
    def ransackable_attributes(auth_object = nil)
      %w[title description site_url feed_url]
    end

    def ransackable_associations(auth_object = nil)
      []
    end

    def fetch_and_save_items
      scope = not_stopped.needs_check_now.by_check_priority
      # channel_id % 100 < ROLLOUT_PERCENT のチャンネルは fetcher (Rust) が取るので積まない
      percent = FetcherRollout.percent
      scope = scope.where("channels.id % 100 >= ?", percent) if percent.positive?

      scope.find_each do |channel|
        ChannelItemsUpdaterJob.perform_later(channel_id: channel.id)
      end
    end

    def add(url)
      feed = nil
      feed_url = nil
      normalization_result = nil

      begin
        normalization_result = fetch_and_normalize_feed(url)
        feed = normalization_result[:feed]
        feed_url = url
      rescue Feedjira::NoParserAvailable
        feed_url = Feedbag.find(url).first
        if feed_url
          normalization_result = fetch_and_normalize_feed(feed_url)
          feed = normalization_result[:feed]
        end
      end

      return nil if feed.nil?
      return nil if feed_url.nil?
      save_from(feed_url, normalization_result)
    end

    def preview(url)
      feed = nil
      feed_url = nil
      normalization_result = nil

      begin
        normalization_result = fetch_and_normalize_feed(url)
        feed = normalization_result[:feed]
        feed_url = url
      rescue Feedjira::NoParserAvailable
        feed_url = Feedbag.find(url).first
        if feed_url
          normalization_result = fetch_and_normalize_feed(feed_url)
          feed = normalization_result[:feed]
        end
      end

      return nil if feed.nil?
      return nil if feed_url.nil?

      feed.url = feed.url.strip if feed.url

      parameters = build_from(feed, feed_url)
      parameters.merge!(
        feed_url: feed_url,
        applied_filters: normalization_result[:applied_filters],
        filter_details: normalization_result[:filter_details]
      )

      Channel.new(parameters)
    end

    # フィードを取得し、正規化・パースを行う共通メソッド
    def fetch_and_normalize_feed(feed_url)
      http_response = Httpc.get_with_redirect_info(feed_url)
      # 相対URLの解決基準は、リダイレクト後のURLを使う
      normalization_result = FeedNormalizer.normalize_and_parse(http_response[:body], http_response[:final_url] || feed_url)

      # リダイレクト情報を追加
      normalization_result[:redirect_info] = {
        redirected: http_response[:redirected],
        final_url: http_response[:final_url]
      }

      normalization_result
    end

    def save_from(feed_url, normalization_result = nil)
      # 正規化結果が渡されていない場合は、新規に取得・正規化する
      normalization_result ||= fetch_and_normalize_feed(feed_url)

      feed = normalization_result[:feed]
      feed.url = feed.url.strip if feed.url

      # リダイレクトされた場合は、最終的なURLを使用する
      redirect_info = normalization_result[:redirect_info]
      final_feed_url = redirect_info&.dig(:redirected) ? redirect_info[:final_url] : feed_url

      parameters = build_from(feed, final_feed_url)

      # 認識できないフィード形式の場合はスキップ。取得のたびに同じ理由で起きるので、Sentry には送らずログに留める
      if parameters.nil?
        Rails.logger.warn "[Channel] Skipped channel update (unrecognized feed format) - Feed: #{feed_url}, Class: #{feed.class.name}"
        return Channel.find_by(feed_url: feed_url)
      end

      parameters.merge!(
        applied_filters: normalization_result[:applied_filters],
        filter_details: normalization_result[:filter_details]
      )

      # リダイレクトされた場合の処理
      if redirect_info&.dig(:redirected)
        # 旧URLのチャンネルが存在する場合は、feed_urlを更新する
        channel = Channel.find_by(feed_url: feed_url)
        if channel
          Rails.logger.info "[Channel] Detected redirect from #{feed_url} to #{final_feed_url}, updating existing channel ##{channel.id}"
          begin
            channel.update!(parameters.merge(feed_url: final_feed_url))
          rescue ActiveRecord::RecordInvalid => e
            raise unless e.record.errors.of_kind?(:feed_url, :taken)

            # リダイレクト先URLで既にChannelが存在する場合は、そちらを更新
            channel = Channel.find_by!(feed_url: final_feed_url)
            channel.update(parameters)
          end
        else
          # 旧URLのチャンネルが存在しない場合は、新URLでチャンネルを作成
          channel = Channel.find_or_initialize_by(feed_url: final_feed_url)
          channel.update(parameters)
        end
      else
        # リダイレクトされていない場合は、通常の処理
        channel = Channel.find_or_initialize_by(feed_url: feed_url)
        channel.update(parameters)
      end

      channel
    end

    def build_from(feed, feed_url = nil)
      case feed
      when Feedjira::Parser::RSS
        build_from_rss(feed, feed_url)
      when Feedjira::Parser::Atom
        build_from_atom(feed, feed_url)
      when Feedjira::Parser::ITunesRSS
        build_from_itunes_rss(feed, feed_url)
      when Feedjira::Parser::AtomYoutube
        build_from_atom_youtube(feed, feed_url)
      when Feedjira::Parser::AtomGoogleAlerts
        build_from_atom(feed, feed_url)
      end
    end

    def build_from_rss(feed, feed_url = nil)
      # feed.urlが相対パスの場合はfeed_urlを使う
      site_url = normalize_url(feed.url, feed_url)
      og = OpenGraph.new(site_url) rescue nil
      {
        title: feed.title,
        description: feed.description,
        site_url: site_url,
        image_url: og&.image
      }
    end

    def build_from_atom(feed, feed_url = nil)
      # feed.urlが相対パスの場合はfeed_urlを使う
      site_url = normalize_url(feed.url, feed_url)
      og = OpenGraph.new(site_url) rescue nil
      {
        title: feed.title,
        description: feed.description,
        site_url: feed.links.first || site_url,
        image_url: og&.image
      }
    end

    def build_from_itunes_rss(feed, feed_url = nil)
      site_url = normalize_url(feed.url, feed_url)
      {
        title: feed.title,
        description: feed.description,
        site_url: site_url,
        image_url: feed.itunes_image
      }
    end

    def build_from_atom_youtube(feed, feed_url = nil)
      site_url = normalize_url(feed.url, feed_url)
      og = OpenGraph.new(site_url) rescue nil
      {
        title: feed.title,
        description: og&.description,
        site_url: site_url,
        image_url: og&.image
      }
    end

    def normalize_url(url, feed_url)
      return feed_url if url.blank?

      # <link> の前後に改行や空白が入っているフィードがあるので取り除く
      url = url.strip

      # 絶対URLの場合はそのまま返す
      return url if url.start_with?("http://", "https://")

      # 相対URLの場合はfeed_urlのドメインを使って絶対URLに変換
      return feed_url unless feed_url

      uri = Addressable::URI.parse(feed_url)
      port_str = (uri.port && uri.port != uri.default_port) ? ":#{uri.port}" : ""
      base_url = "#{uri.scheme}://#{uri.host}#{port_str}"

      if url.start_with?("/")
        "#{base_url}#{url}"
      else
        Addressable::URI.join(base_url, url).to_s
      end
    rescue Addressable::URI::InvalidURIError
      # 解決できない文字列はそのまま返す (取り込み全体を止めない)。あとで保存に失敗しても
      # 気づけるよう Sentry に知らせる
      Sentry.capture_message("Unresolvable channel link", level: :warning, extra: { url: url, feed_url: feed_url })
      url
    end

    def similar_to(channel)
      Channel.ransack({
        g: { "0" => { m: "or", title_i_cont: channel.title, site_url_i_cont: channel.site_url } }
      }).result
    end

    def classify_urls(urls)
      existing_urls = []
      new_urls = []

      urls.each do |url|
        if exists?(feed_url: url)
          existing_urls << url
        else
          new_urls << url
        end
      end

      [ existing_urls, new_urls ]
    end

    # 最新のアイテムを持つチャンネルを効率的に取得
    def with_recent_items(limit: 12, items_per_channel: 3)
      channels = with_recent_activity.limit(limit)

      # 各チャンネルの最新アイテムを一括取得
      channel_ids = channels.map(&:id)
      return channels if channel_ids.empty?

      # LATERALで各Channelごとにindexの先頭N件だけを読む
      # (Window関数だと対象Channelのitemsを全件読んでから絞ることになる)
      sql = Item.connection.execute(
        ActiveRecord::Base.sanitize_sql_array([
          <<~SQL,
            SELECT recent.id, recent.channel_id, recent.guid, recent.title, recent.url,
                   recent.published_at, recent.created_at, recent.updated_at,
                   recent.image_url, recent.data
            FROM unnest(ARRAY[?]::bigint[]) AS target_channel_id
            JOIN LATERAL (
              SELECT * FROM items
              WHERE items.channel_id = target_channel_id
              ORDER BY items.id DESC
              LIMIT ?
            ) recent ON true
            ORDER BY recent.channel_id, recent.id DESC
          SQL
          channel_ids,
          items_per_channel
        ])
      )

      recent_items = sql.map { |row| Item.instantiate(row) }

      # メモリ上でグループ化（パフォーマンス最適化）
      items_by_channel = recent_items.group_by(&:channel_id)

      # 各チャンネルに最新アイテムを関連付け
      channels.each do |channel|
        items = items_by_channel[channel.id] || []
        channel.define_singleton_method(:recent_items) { items }
      end

      channels
    end
  end

  def update_info
    Channel.save_from(feed_url)
  end

  def fetch_and_save_items(mode = :only_non_existing)
    # FeedNormalizerを使って正規化とパースを実行
    normalization_result = self.class.fetch_and_normalize_feed(feed_url)
    feed = normalization_result[:feed]

    # リダイレクトが検出された場合は、feed_urlを更新する
    redirect_info = normalization_result[:redirect_info]
    if redirect_info&.dig(:redirected)
      final_feed_url = redirect_info[:final_url]
      Rails.logger.info "[Channel] Detected redirect from #{feed_url} to #{final_feed_url}, updating channel ##{id}"
      begin
        update!(feed_url: final_feed_url)
      rescue ActiveRecord::RecordInvalid => e
        raise unless e.record.errors.of_kind?(:feed_url, :taken)

        existing_channel = Channel.find_by(feed_url: final_feed_url)
        Rails.logger.warn "[Channel] Redirect target #{final_feed_url} already exists as channel ##{existing_channel&.id}, stopping channel ##{id}"

        # 旧チャンネルを停止して、リダイレクト先チャンネルに処理を委譲
        ChannelStopper.find_or_create_by!(channel: self) do |stopper|
          stopper.reason = "Redirect target #{final_feed_url} already exists as channel ##{existing_channel&.id}"
        end

        return # items保存をスキップ
      end
    end

    entries =
      if mode == :all
        feed.entries
      elsif mode == :only_non_existing
        # エントリごとに問い合わせると N+1 になるので、guid の候補をまとめて1回で引く
        candidates = feed.entries.flat_map { [ entry_id_of(_1), _1.url ] }.compact
        existing_guids = self.items.where(guid: candidates).pluck(:guid).to_set
        feed.entries.reject { existing_guids.include?(entry_id_of(_1)) || existing_guids.include?(_1.url) }
      else
        # only_recent: ソートして新しい順に10件取得
        feed.entries.sort_by { _1.published || Time.at(0) }.reverse.take(10)
      end

    # 新しい方から見て2件以内のエントリだけ、新規Itemとして保存できたら通知する
    notifiable_guids = feed.entries.select(&:published).sort_by(&:published).last(2).flat_map { [ entry_id_of(_1), _1.url ] }.compact

    success_count = 0
    error_count = 0

    # only_recentは既にソート済みなのでreverseだけで昇順になる
    sorted_entries = if mode == :only_recent
      entries.reverse
    else
      entries.sort_by { _1.published || Time.at(0) }
    end

    sorted_entries.each do |entry|
      begin
        url = entry.url.presence ||
              (entry.respond_to?(:enclosure_url) && entry.enclosure_url.presence) ||
              self.site_url.presence

        if url.blank?
          log_skipped_entry(entry, "no_url")
          next
        end

        url = url.strip

        encoded_url = url.chars.map { |c|
          if c.bytesize > 1
            URI.encode_www_form_component(c)
          elsif c == '"'
            "%22"
          else
            c
          end
        }.join

        guid = entry_id_of(entry) || entry.url
        if guid.nil?
          log_skipped_entry(entry, "no_guid")
          next
        end

        item = self.items.find_or_initialize_by(guid: guid)
        new_item = item.new_record?

        image_url =
          if entry.respond_to?(:itunes_image) && entry.itunes_image
            entry.itunes_image
          elsif guid.start_with?("yt:video:")
            # YouTube は feed の media:thumbnail (hqdefault) より大きい maxresdefault を使う
            "https://img.youtube.com/vi/%s/maxresdefault.jpg" % guid.sub("yt:video:", "")
          elsif entry.respond_to?(:image) && entry.image
            entry.image
          elsif !new_item
            # 保存済みのItemは、画像が見つからなかった場合も含めて取り直さない
            item.image_url
          else
            sleep 2
            OpenGraph.new(encoded_url).image rescue nil
          end

        parameters = {
          guid: guid,
          title: entry.title,
          url: encoded_url,
          image_url: image_url,
          published_at: entry.published,
          data: entry.to_h
        }
        if new_item
          Rails.logger.info "[Channel] Saving new item: #{entry.title} (#{encoded_url})"
        end

        item.update!(parameters)
        success_count += 1

        ItemCreationNotifierJob.perform_later(item.id) if new_item && guid.in?(notifiable_guids)
      rescue ActiveRecord::RecordNotUnique
        # ほかの取得が同じ Item を先に保存した (#853)
        success_count += 1
      rescue ActiveRecord::RecordInvalid => e
        # ほかの取得が同じ Item を先に保存した (#853)
        if e.record.errors.of_kind?(:guid, :taken)
          success_count += 1
          next
        end

        error_count += 1

        log_skipped_entry(entry, "validation_failed", e.message)
      rescue StandardError => e
        error_count += 1

        # 予期しないエラーはerrorレベルで送信
        Sentry.capture_exception(e, extra: {
          channel_id: self.id,
          channel_title: self.title,
          item_title: entry.title,
          item_guid: entry_id_of(entry) || entry.url,
          error_count: error_count,
          success_count: success_count
        })

        Rails.logger.error "[Channel] Failed to save item - Channel: #{self.id}, Item: #{entry.title} - Error: #{e.class.name}: #{e.message}"
      end
    end

    # 処理結果のサマリーログ
    if error_count > 0
      Rails.logger.warn "[Channel] Item processing completed - Channel: #{self.id} - Success: #{success_count}, Errors: #{error_count}"
    end
  end

  def owned_by?(user)
    self.owners.exists?(id: user.id)
  end

  def subscribed_by?(user)
    self.subscribers.exists?(id: user.id)
  end

  def favicon_url
    url = site_url || items.order(id: :desc).first&.url
    return "" if url.nil?

    host = Addressable::URI.parse(url).host
    return "" if host.nil?

    "https://www.google.com/s2/favicons?domain_url=#{host}"
  rescue Addressable::URI::InvalidURIError
    ""
  end

  def image_url_or_placeholder
    return image_url if image_url&.match?(Item::DISPLAYABLE_IMAGE_URL)

    "https://placehold.jp/30/cccccc/ffffff/300x300.png?text=#{URI.encode_www_form_component(self.title)}"
  end

  def mark_items_checked!
    # update! ではなく update_column を使う。
    # fetch_and_save_items 後にassociationキャッシュに無効なItemが残っていると
    # update! が関連レコードのバリデーションを巻き込んで失敗するため。
    # last_items_checked_at の更新にvalidation/callbackは不要。
    update_column(:last_items_checked_at, Time.current)
  end

  def set_check_interval!
    # 各期間内のアイテム数をカウント
    items_1_week = items.where("published_at > ?", 1.week.ago).count
    items_2_weeks = items.where("published_at > ?", 2.weeks.ago).count
    items_1_month = items.where("published_at > ?", 1.month.ago).count
    items_2_months = items.where("published_at > ?", 2.months.ago).count

    interval = if items_1_week >= 3
                 1   # 1時間毎
    elsif items_2_weeks >= 2
                 3   # 3時間毎
    elsif items_1_month >= 2
                 4   # 4時間毎
    elsif items_2_months >= 1
                 12  # 12時間毎
    else
                 24  # 24時間毎（デフォルト）
    end

    # update! ではなく update_column を使う (mark_items_checked! と同じ理由、#828)。
    # fetch_and_save_items 後に association キャッシュに無効な Item が残っていると、
    # update! が関連レコードのバリデーションを巻き込んで失敗するため。
    update_column(:check_interval_hours, interval)
  end

  def add_schedule(day_of_week:, hour:)
    fixed_schedules.create!(
      day_of_week: day_of_week,
      hour: hour
    )
  end

  def remove_schedule(day_of_week:, hour:)
    fixed_schedules.find_by(day_of_week: day_of_week, hour: hour)&.destroy
  end

  def adjust_schedules!
    result = { added: [], removed: [] }

    # 十分なデータがない場合は何もしない
    return result if items.count < 20

    # 直近1ヶ月以内にアイテムがない場合は全スケジュールを削除
    latest_item = items.order(published_at: :desc).first
    if latest_item.published_at < 1.month.ago
      result[:removed] = fixed_schedules.pluck(:day_of_week, :hour)
      fixed_schedules.destroy_all
      return result
    end

    patterns = analyze_publishing_patterns(item_count: 20)
    current_schedules = fixed_schedules.pluck(:day_of_week, :hour).to_set

    # 条件を満たすパターンを追加
    patterns.select { |_, count| count >= 6 }.each do |(day_of_week, hour), _|
      next if current_schedules.include?([ day_of_week, hour ])

      begin
        add_schedule(day_of_week: day_of_week, hour: hour)
        result[:added] << [ day_of_week, hour ]
        Rails.logger.info "Added schedule for Channel ##{id}: #{day_of_week_name(day_of_week)} #{hour}:00"
      rescue ActiveRecord::RecordInvalid => e
        Rails.logger.warn "Failed to add schedule: #{e.message}"
      end
    end

    # 条件を満たさなくなったスケジュールを削除
    current_schedules.each do |day_of_week, hour|
      pattern_count = patterns[[ day_of_week, hour ]] || 0
      if pattern_count < 6
        remove_schedule(day_of_week: day_of_week, hour: hour)
        result[:removed] << [ day_of_week, hour ]
        Rails.logger.info "Removed schedule for Channel ##{id}: #{day_of_week_name(day_of_week)} #{hour}:00 (only #{pattern_count} items found)"
      end
    end

    result
  end

  def analyze_publishing_patterns(item_count: 20)
    recent_items = items.order(published_at: :desc).limit(item_count)

    # 曜日と時間帯のパターンをカウント
    patterns = Hash.new(0)

    recent_items.each do |item|
      next unless item.published_at

      # タイムゾーンを考慮（日本時間として処理）
      published_time = item.published_at.in_time_zone("Asia/Tokyo")
      day_of_week = published_time.wday
      hour = published_time.hour

      patterns[[ day_of_week, hour ]] += 1
    end

    # ソートして返す（頻度の高い順）
    patterns.sort_by { |_, count| -count }.to_h
  end

  def publishing_pattern_summary(item_count: 20)
    if items.count < 20
      return "Not enough items for analysis (minimum 20 required, current: #{items.count})"
    end

    latest_item = items.order(published_at: :desc).first
    if latest_item.published_at < 1.month.ago
      return "No recent activity (last item: #{latest_item.published_at.strftime('%Y-%m-%d')})"
    end

    patterns = analyze_publishing_patterns(item_count: item_count)
    current_schedules = fixed_schedules.pluck(:day_of_week, :hour).to_set

    summary = [ "Publishing patterns for #{title} (last #{item_count} items):" ]
    patterns.each do |(day_of_week, hour), count|
      percentage = (count.to_f / item_count * 100).round(1)
      status = if count >= 6
                 current_schedules.include?([ day_of_week, hour ]) ? "[Scheduled]" : "[Will be scheduled]"
      else
                 current_schedules.include?([ day_of_week, hour ]) ? "[Will be removed]" : ""
      end
      summary << "  %s %2d:00 - %d items (%5.1f%% ) %s" % [ day_of_week_name(day_of_week), hour, count, percentage, status ]
    end

    # 現在のスケジュールで、パターンに含まれないもの
    current_schedules.each do |day_of_week, hour|
      next if patterns.key?([ day_of_week, hour ])
      summary << "  %s %2d:00 - 0 items (0.0%) [Will be removed]" % [ day_of_week_name(day_of_week), hour ]
    end

    summary.join("\n")
  end

  def notify_channel_change
    prefix = previous_changes.key?(:id) ? "New channel created" : "Channel updated"
    # last_items_checked_at・updated_at・フィルタの適用状況の変更は無視する
    ignored_fields = %w[last_items_checked_at applied_filters filter_details updated_at created_at]
    significant_changes = previous_changes.except(*ignored_fields)

    changed_fields = significant_changes.keys.map { |field| "# #{field}\n- [Old] #{significant_changes[field].first}\n- [New] #{significant_changes[field].last}" }
    return if changed_fields.empty?

    content = [
      "[#{prefix}] #{title} <#{channel_url(self)}>",
      "```",
      changed_fields.join("\n\n"),
      "```"
    ].join("\n")

    DiscoPosterJob.perform_later(content: content, channel: :content_updates)
  end

  def to_discord_more_embed
    {
      title: "Check out more recent items in #{title}",
      url: channel_url(self)
    }
  end

  def to_slack_header_block
    {
      type: "section",
      text: {
        type: "mrkdwn",
        text: "<%s|#{title}> 's recent items 📨" % [
          channel_url(self)
        ]
      }
    }
  end

  def to_slack_more_block
    {
      type: "section",
      text: {
        type: "mrkdwn",
        text: "Check out more recent items in <%s|#{title}>" % [
          channel_url(self)
        ]
      }
    }
  end

  private

  def day_of_week_name(day)
    %w[Sun Mon Tue Wed Thu Fri Sat][day]
  end

  # RSS の空の <guid/> は Feedjira (sax-machine) で :no_buffer になるので、無いものとして扱う。
  # 空白だけのguid (<guid> </guid> 等) も無いものとして扱うが、判定のためだけにstripし、
  # 保存されるguid自体は (このメソッドの呼び出し元で) stripしない
  def entry_id_of(entry)
    id = entry.entry_id
    return nil if id.nil? || id == :no_buffer || id.to_s.strip.empty?

    id
  end

  # スキップした entry をログに残す。次の取得でも同じようにスキップされるので Sentry には送らない。
  # FetcherGolden はこの通知を購読して、スキップした entry と理由を集める
  def log_skipped_entry(entry, reason, detail = nil)
    ActiveSupport::Notifications.instrument("skip_entry.channel", title: entry.title, reason:)
    message = "[Channel] Skipped item (#{reason}) - Channel: #{id}, Item: #{entry.title}"
    message += " - #{detail}" if detail
    Rails.logger.warn message
  end
end
