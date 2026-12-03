require "test_helper"

class DiscoTest < ActiveSupport::TestCase
  # dyno の停止中など、STDOUT/STDERR の先のパイプが閉じている状態を作る
  def broken_pipe
    reader, writer = IO.pipe
    reader.close
    @broken_pipes << writer
    writer
  end

  setup do
    @broken_pipes = []
    @original_stdout = $stdout
    @original_stderr = $stderr
    @original_logger = Rails.logger
    $stdout = broken_pipe
    $stderr = broken_pipe
    Rails.logger = ActiveSupport::Logger.new(broken_pipe)
    Disco.stubs(:webhook_url_for).returns("https://discord.example.com/webhook")
  end

  teardown do
    $stdout = @original_stdout
    $stderr = @original_stderr
    Rails.logger = @original_logger
    @broken_pipes.each(&:close)
  end

  test "投稿に成功したあと STDOUT やログに書けなくても例外を上げない" do
    Faraday.expects(:post).returns(OpenStruct.new(status: 204, body: ""))

    assert_nothing_raised { Disco.post({ content: "foo" }) }
  end

  test "投稿に失敗したあと STDOUT やログに書けなくても例外を上げない" do
    Faraday.expects(:post).returns(OpenStruct.new(status: 400, body: "bad request"))

    assert_nothing_raised { Disco.post({ content: "foo" }) }
  end
end
