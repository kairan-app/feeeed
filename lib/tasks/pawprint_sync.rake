namespace :pawprint_sync do
  desc "Backfill existing Pawprints to the configured external sync endpoint"
  task backfill: :environment do
    dry_run = ENV["DRY_RUN"] == "1"
    unless dry_run || PawprintSyncClient.enabled?
      abort "PAWPRINT_SYNC_URL and PAWPRINT_SYNC_TOKEN must be set (or pass DRY_RUN=1)"
    end

    batch_size = ENV.fetch("BATCH_SIZE", PawprintSyncClient::DEFAULT_BATCH_SIZE).to_i
    scope = Pawprint.all
    scope = scope.where(user_id: ENV["USER_ID"].to_i) if ENV["USER_ID"].present?

    stats = PawprintSyncClient.backfill(scope: scope, batch_size: batch_size, dry_run: dry_run)
    puts "Done: #{stats.inspect}"
  end
end
