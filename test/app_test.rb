# frozen_string_literal: true

require_relative 'test_helper'
require 'json'
require 'stringio'

class AppTest < Minitest::Test
  class FakeRestic
    attr_reader :backup_path_calls, :check_calls, :database_file_calls, :ensure_repository_calls,
                :latest_snapshot_calls, :prune_calls, :restore_snapshot_calls, :unlock_calls,
                :write_dump_calls, :pipe_dump_calls

    def initialize
      @backup_path_calls = []
      @check_calls = 0
      @database_file_calls = []
      @ensure_repository_calls = 0
      @latest_snapshot_calls = []
      @prune_calls = 0
      @restore_snapshot_calls = []
      @unlock_calls = 0
      @write_dump_calls = []
      @pipe_dump_calls = []
      @database_snapshot = 'latest-database-snapshot'
      @files_snapshot = 'latest-files-snapshot'
      @snapshot_time = nil
      @staged_files = {}
      @dump_bytes = 'dump-bytes'
      @database_file_path = 'database.dump'
    end

    def ensure_repository
      @ensure_repository_calls += 1
    end

    def backup_paths(paths, tags:)
      @backup_path_calls << { paths: paths, tags: tags }
    end

    def prune
      @prune_calls += 1
      [KamalBackup::CommandResult.new(stdout: "pruned\n", stderr: '', status: 0)]
    end

    def check
      @check_calls += 1
      KamalBackup::CommandResult.new(stdout: 'checked', stderr: '', status: 0)
    end

    def unlock
      @unlock_calls += 1
      KamalBackup::CommandResult.new(stdout: "unlocked\n", stderr: '', status: 0)
    end

    attr_writer :database_snapshot, :files_snapshot, :snapshot_list, :snapshot_time, :dump_bytes,
                :database_file_path

    def snapshots_json
      @snapshot_list || []
    end

    def latest_snapshot(tags:)
      @latest_snapshot_calls << tags
      snapshot_time = @snapshot_time || Time.now.utc.iso8601

      if tags.include?('type:database')
        { 'short_id' => @database_snapshot, 'time' => snapshot_time }
      elsif @files_snapshot
        { 'short_id' => @files_snapshot, 'time' => snapshot_time }
      end
    end

    def database_file(snapshot, adapter, database_name: nil)
      @database_file_calls << { snapshot: snapshot, adapter: adapter, database_name: database_name }
      @database_file_path
    end

    def write_dump_to_path(snapshot, filename, target_path, overwrite: false)
      @write_dump_calls << {
        snapshot: snapshot,
        filename: filename,
        target_path: target_path,
        overwrite: overwrite
      }
      File.write(target_path, @dump_bytes)
      target_path
    end

    def pipe_dump_to_io(snapshot, filename, io)
      @pipe_dump_calls << { snapshot: snapshot, filename: filename, io: io }
      io.write(@dump_bytes)
      true
    end

    def stage_file(snapshot, path, content)
      @staged_files[snapshot] ||= []
      @staged_files[snapshot] << { path: path, content: content }
    end

    def restore_snapshot(snapshot, target)
      @restore_snapshot_calls << { snapshot: snapshot, target: target }

      Array(@staged_files[snapshot]).each do |entry|
        path = File.join(target, entry.fetch(:path).sub(%r{\A/+}, ''))
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, entry.fetch(:content))
      end
    end
  end

  class FakeDatabase
    attr_reader :backup_calls, :config, :current_restore_calls, :scratch_restore_calls, :adapter_name,
                :current_target_identifier

    def initialize(adapter_name: 'sqlite', current_target_identifier: nil, database_name: 'app')
      @adapter_name = adapter_name
      @current_target_identifier = current_target_identifier || default_current_target_identifier(adapter_name)
      @config = Struct.new(:database_name).new(database_name)
      @backup_calls = []
      @current_restore_calls = []
      @scratch_restore_calls = []
    end

    def dump_extension
      case adapter_name
      when 'postgres' then 'pgdump'
      when 'mysql' then 'sql'
      else 'sqlite3'
      end
    end

    def backup(restic)
      @backup_calls << { restic: restic }
    end

    def restore_to_current(restic, snapshot, filename)
      @current_restore_calls << { restic: restic, snapshot: snapshot, filename: filename }
    end

    def restore_to_scratch(restic, snapshot, filename, target:)
      @scratch_restore_calls << { restic: restic, snapshot: snapshot, filename: filename, target: target }
    end

    def scratch_target_identifier(target)
      case adapter_name
      when 'sqlite'
        target
      else
        "db/#{target}"
      end
    end

    private

    def default_current_target_identifier(adapter_name)
      case adapter_name
      when 'sqlite'
        '/tmp/app_development.sqlite3'
      when 'mysql'
        'mysql/app_production'
      else
        'db/app_production'
      end
    end
  end

  def test_backup_creates_one_file_snapshot_for_all_paths
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      first_path = File.join(dir, 'storage')
      second_path = File.join(dir, 'uploads')
      state = File.join(dir, 'state')
      File.write(db, '')
      FileUtils.mkdir_p(first_path)
      FileUtils.mkdir_p(second_path)
      restic = FakeRestic.new
      database = FakeDatabase.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => "#{first_path}:#{second_path}",
          'KAMAL_BACKUP_STATE_DIR' => state
        ),
        restic: restic,
        database: database
      )

      result = app.backup

      assert_equal 1, restic.ensure_repository_calls
      assert_equal 1, database.backup_calls.size
      assert_equal 1, restic.backup_path_calls.size
      assert_equal [first_path, second_path], restic.backup_path_calls.first.fetch(:paths)
      assert_equal ['type:files'], restic.backup_path_calls.first.fetch(:tags)
      assert_equal 1, restic.prune_calls
      assert_equal 'backup_result', result.fetch(:kind)
      assert_equal 'latest-database-snapshot', result.fetch(:databases).first.fetch(:snapshot)
      assert_equal 'latest-files-snapshot', result.fetch(:files).fetch(:snapshot)
      assert_equal 'latest-files-snapshot',
                   JSON.parse(File.read(app.config.last_backup_path)).fetch('files').fetch('snapshot')
    end
  end

  RESTIC_KEY_ID = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'

  def test_backup_syncs_r2_after_recording_the_restic_backup
    Dir.mktmpdir do |dir|
      calls = []
      envs = []
      rclone = lambda do |spec|
        calls << spec.argv
        envs << spec.env
        raise KamalBackup::CommandError.new('rclone failed', command: spec) unless spec.argv[1] == 'lsf'

        ''
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone)

      assert_raises(KamalBackup::CommandError) { app.backup }

      assert_equal [%w[rclone sync kamalbackupr2:production kamalbackups3:my-backups/r2 --max-duration 43200s
                       --retries 1 --update --use-server-modtime]],
                   r2_sync_calls(calls)
      assert(envs.all? { |env| env.keys.all? { |key| key.start_with?('RCLONE_', 'AWS_') } })
      assert File.file?(app.config.last_backup_path)
    end
  end

  def test_backup_refuses_an_r2_sync_that_would_touch_a_restic_repository
    repository = ['config', "keys/#{RESTIC_KEY_ID}"]
    [
      ['kamalbackups3:my-backups/r2', { 'my-backups' => repository }, 'my-backups'],
      ['kamalbackups3:a/b/c/r2', { 'a/b' => repository }, 'a/b'],
      ['kamalbackups3:my-backups/restic', { 'my-backups/restic' => repository }, 'my-backups/restic'],
      ['kamalbackups3:my-backups/app', { 'my-backups/app' => ['restic/config', "restic/keys/#{RESTIC_KEY_ID}"] },
       'my-backups/app/restic']
    ].each do |destination, listings, found|
      Dir.mktmpdir do |dir|
        calls = []
        app = r2_overlap_app(dir, 'b2:elsewhere:restic', destination, fake_rclone(calls, listings))

        error = assert_raises(KamalBackup::ConfigurationError, destination) { app.backup }

        assert_equal "#{KamalBackup::App::R2_MIRROR_FAILED}r2 destination overlaps the restic repository at #{found}; use separate prefixes",
                     error.message
        assert_empty r2_sync_calls(calls)
        assert File.file?(app.config.last_backup_path)
      end
    end
  end

  def test_backup_syncs_r2_over_mirrored_files_that_only_look_like_restic
    Dir.mktmpdir do |dir|
      calls = []
      listings = { 'my-backups/r2' => ["settings/keys/#{RESTIC_KEY_ID}", 'other/config', 'certs/keys/id.pem', 'certs/config'],
                   'kamalbackupr2:production' => ['image.png'] }
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2',
                           fake_rclone(calls, listings))

      app.backup

      assert_equal 1, r2_sync_calls(calls).size
    end
  end

  def test_backup_refuses_to_mirror_an_r2_bucket_that_holds_a_restic_repository
    [
      [['restic/config', "restic/keys/#{RESTIC_KEY_ID}"], 'production/restic'],
      [['config', "keys/#{RESTIC_KEY_ID}"], 'production']
    ].each do |in_r2, found|
      Dir.mktmpdir do |dir|
        calls = []
        app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2',
                             fake_rclone(calls, 'kamalbackupr2:production' => in_r2))

        error = assert_raises(KamalBackup::ConfigurationError, found) { app.backup }

        assert_equal "#{KamalBackup::App::R2_MIRROR_FAILED}r2 bucket holds a restic repository at #{found}; " \
                     'the mirror does not copy restic repositories', error.message
        assert_empty r2_sync_calls(calls)
        assert File.file?(app.config.last_backup_path)
      end
    end
  end

  def test_backup_syncs_r2_when_the_destination_bucket_lists_as_missing
    Dir.mktmpdir do |dir|
      calls = []
      rclone = lambda do |spec|
        calls << spec.argv
        raise KamalBackup::CommandError.new('directory not found', command: spec, status: 3) if spec.argv[1] == 'lsf'
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone)

      app.backup

      assert_equal 1, r2_sync_calls(calls).size
    end
  end

  def test_backup_does_not_sync_r2_when_the_destination_cannot_be_listed
    Dir.mktmpdir do |dir|
      calls = []
      rclone = lambda do |spec|
        calls << spec.argv
        raise KamalBackup::CommandError.new('AccessDenied', command: spec, status: 1) if spec.argv[1] == 'lsf'
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone)

      error = assert_raises(KamalBackup::CommandError) { app.backup }

      assert_equal "#{KamalBackup::App::R2_MIRROR_FAILED}AccessDenied", error.message
      assert_empty r2_sync_calls(calls)
      assert File.file?(app.config.last_backup_path)
    end
  end

  def test_backup_limits_the_r2_sync_to_half_the_schedule
    Dir.mktmpdir do |dir|
      calls = []
      rclone = lambda do |spec|
        calls << spec.argv
        raise KamalBackup::CommandError.new('rclone failed', command: spec, status: 10) unless spec.argv[1] == 'lsf'

        ''
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                           'BACKUP_SCHEDULE_SECONDS' => '3600')

      error = assert_raises(KamalBackup::CommandError) { app.backup }

      assert_equal %w[--max-duration 1800s --retries 1], r2_sync_calls(calls).first[4, 4]
      assert_equal "#{KamalBackup::App::R2_MIRROR_FAILED}rclone sync stopped at its 1800s limit, half the backup schedule less the checks " \
                   'before it; the next backup tries again', error.message
      assert_equal 10, error.status
    end
  end

  def test_backup_keeps_only_the_end_of_rclone_output_when_the_r2_sync_fails
    Dir.mktmpdir do |dir|
      stderr = (1..5000).map { |index| "ERROR : object-#{index}: Failed to copy: AccessDenied\n" }.join
      rclone = lambda do |spec|
        raise KamalBackup::CommandError.new('command failed', command: spec, status: 1, stderr: stderr) unless spec.argv[1] == 'lsf'

        ''
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone)

      error = assert_raises(KamalBackup::CommandError) { app.backup }

      assert_match(/\Athe backup was recorded, but the r2 mirror failed: rclone sync failed \(1\); last rclone output:\n/,
                   error.message)
      assert_includes error.message, 'object-5000:'
      assert_includes error.message, 'object-4981:'
      refute_includes error.message, 'object-4980:'
      assert_equal 1, error.status
      assert File.file?(app.config.last_backup_path)
    end
  end

  def test_backup_names_a_signal_that_stopped_the_r2_sync
    Dir.mktmpdir do |dir|
      rclone = lambda do |spec|
        raise KamalBackup::CommandError.new('command failed', command: spec, status: nil) unless spec.argv[1] == 'lsf'

        ''
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone)

      error = assert_raises(KamalBackup::CommandError) { app.backup }

      assert_includes error.message, 'r2 mirror failed: rclone sync was stopped by a signal'
      assert File.file?(app.config.last_backup_path)
    end
  end

  def test_backup_refuses_to_empty_the_mirror_from_an_empty_r2_bucket
    Dir.mktmpdir do |dir|
      calls = []
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2',
                           fake_rclone(calls, 'my-backups/r2' => ['image.png']))

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup }

      assert_match(%r{r2 bucket production lists no objects but the mirror at my-backups/r2 has some}, error.message)
      assert_empty r2_sync_calls(calls)
      assert File.file?(app.config.last_backup_path)
    end
  end

  def test_backup_refuses_to_replace_the_mirror_with_another_r2_bucket
    { 'R2_SYNC_SOURCE' => 'kamalbackupr2:staging',
      'RCLONE_CONFIG_KAMALBACKUPR2_ENDPOINT' => 'https://other.r2.cloudflarestorage.com' }.each do |key, value|
      Dir.mktmpdir do |dir|
        calls = []
        rclone = fake_mirror_rclone(calls, 'kamalbackupr2:production' => ['image.png'], 'kamalbackupr2:staging' => ['other.png'])
        r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone)
          .backup(force: true)
        calls.clear
        app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone, key => value)

        error = assert_raises(KamalBackup::ConfigurationError, key) { app.backup(force: true) }

        assert_match(%r{the mirror at my-backups/r2 holds r2 bucket production, so a sync from .+ would replace its files},
                     error.message)
        assert_includes error.message, File.join(dir, 'state', 'r2_checked.json')
        assert_raises(KamalBackup::ConfigurationError, key) { app.validate }
        assert_empty r2_sync_calls(calls)
        assert_empty r2_listed_paths(calls)
        assert File.file?(app.config.last_backup_path)

        File.delete(File.join(dir, 'state', 'r2_checked.json'))
        app.backup(force: true)

        assert_equal 1, r2_sync_calls(calls).size
      end
    end
  end

  def test_backup_refuses_another_r2_bucket_after_upgrading_from_a_state_file_without_mirrors
    Dir.mktmpdir do |dir|
      calls = []
      rclone = fake_mirror_rclone(calls, 'kamalbackupr2:production' => ['image.png'], 'kamalbackupr2:staging' => ['other.png'])
      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)
      path = File.join(dir, 'state', 'r2_checked.json')
      File.write(path, JSON.generate(JSON.parse(File.read(path)).except('mirrors')))
      calls.clear
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                           'R2_SYNC_SOURCE' => 'kamalbackupr2:staging')

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup(force: true) }

      assert_includes error.message, 'the mirror at my-backups/r2 holds r2 bucket production, so a sync from staging would'
      assert_empty r2_sync_calls(calls)
    end
  end

  def test_backup_keeps_syncing_the_r2_bucket_after_upgrading_from_a_state_file_without_mirrors
    Dir.mktmpdir do |dir|
      calls = []
      rclone = fake_mirror_rclone(calls, 'kamalbackupr2:production' => ['image.png'])
      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)
      path = File.join(dir, 'state', 'r2_checked.json')
      File.write(path, JSON.generate(JSON.parse(File.read(path)).except('mirrors')))
      calls.clear

      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)

      assert_equal([%w[rclone sync kamalbackupr2:production kamalbackups3:my-backups/r2]],
                   r2_sync_calls(calls).map { |argv| argv.first(4) })
      assert_equal({ 'my-backups/r2' => { 'source' => 'kamalbackupr2:production', 'endpoint' => nil } },
                   JSON.parse(File.read(path))['mirrors'])
    end
  end

  def test_backup_refuses_another_r2_bucket_in_a_mirror_recorded_before_or_below_the_destination
    { 'kamalbackups3:my-backups/r2' => 'my-backups/r2 holds r2 bucket production, so a sync from staging would',
      'kamalbackups3:my-backups/r2/production' =>
        'my-backups/r2/production holds r2 bucket production, so a sync from staging into my-backups/r2 would' }
      .each do |production_destination, message|
      Dir.mktmpdir do |dir|
        calls = []
        rclone = fake_mirror_rclone(calls, 'kamalbackupr2:production' => ['image.png'], 'kamalbackupr2:staging' => ['other.png'])
        r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', production_destination, rclone).backup(force: true)
        r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2-staging', rclone,
                       'R2_SYNC_SOURCE' => 'kamalbackupr2:staging').backup(force: true)
        calls.clear
        app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                             'R2_SYNC_SOURCE' => 'kamalbackupr2:staging')

        error = assert_raises(KamalBackup::ConfigurationError, production_destination) { app.backup(force: true) }

        assert_includes error.message, "the mirror at #{message} replace its files"
        assert_empty r2_sync_calls(calls)
      end
    end
  end

  def test_backup_refuses_another_r2_bucket_in_a_folder_inside_an_earlier_mirror
    Dir.mktmpdir do |dir|
      calls = []
      rclone = fake_mirror_rclone(calls, 'kamalbackupr2:production' => ['image.png', 'staging/kept.png'],
                                         'kamalbackupr2:staging' => ['other.png'])
      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)
      calls.clear
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2/staging', rclone,
                           'R2_SYNC_SOURCE' => 'kamalbackupr2:staging')

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup(force: true) }

      assert_includes error.message, 'the mirror at my-backups/r2 holds r2 bucket production, so a sync from staging ' \
                                     'into my-backups/r2/staging would replace its files'
      assert_empty r2_sync_calls(calls)
    end
  end

  def test_backup_keeps_syncing_an_r2_bucket_into_a_folder_of_a_mirror_that_was_empty
    Dir.mktmpdir do |dir|
      calls = []
      rclone = fake_mirror_rclone(calls, 'kamalbackupr2:staging' => ['other.png'])
      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)
      2.times do
        r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2/staging', rclone,
                       'R2_SYNC_SOURCE' => 'kamalbackupr2:staging').backup(force: true)
      end

      assert_equal(2, r2_sync_calls(calls).count { |argv| argv[2] == 'kamalbackupr2:staging' })
    end
  end

  def test_backup_syncs_the_r2_bucket_fixed_after_a_typo_left_the_mirror_empty
    Dir.mktmpdir do |dir|
      calls = []
      rclone = fake_mirror_rclone(calls, 'kamalbackupr2:production' => ['image.png'])
      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                     'R2_SYNC_SOURCE' => 'kamalbackupr2:prodution').backup(force: true)
      calls.clear

      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)

      assert_equal([%w[rclone sync kamalbackupr2:production kamalbackups3:my-backups/r2]],
                   r2_sync_calls(calls).map { |argv| argv.first(4) })
    end
  end

  def test_backup_syncs_the_r2_bucket_fixed_after_a_typo_was_refused_before_any_sync
    Dir.mktmpdir do |dir|
      calls = []
      rclone = fake_mirror_rclone(calls, 'kamalbackupr2:production' => ['image.png'], 'kamalbackups3:my-backups/r2' => ['image.png'])
      typo = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                            'R2_SYNC_SOURCE' => 'kamalbackupr2:prodution')
      error = assert_raises(KamalBackup::ConfigurationError) { typo.backup(force: true) }
      assert_match(/r2 bucket prodution lists no objects but the mirror/, error.message)
      calls.clear

      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)

      assert_equal([%w[rclone sync kamalbackupr2:production kamalbackups3:my-backups/r2]],
                   r2_sync_calls(calls).map { |argv| argv.first(4) })
    end
  end

  def test_backup_syncs_another_r2_bucket_into_a_new_destination
    Dir.mktmpdir do |dir|
      calls = []
      rclone = fake_tree_rclone(calls, 'kamalbackupr2:production' => ['image.png'], 'kamalbackupr2:staging' => ['other.png'])
      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)
      calls.clear

      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2-staging', rclone,
                     'R2_SYNC_SOURCE' => 'kamalbackupr2:staging').backup(force: true)

      assert_equal([%w[rclone sync kamalbackupr2:staging kamalbackups3:my-backups/r2-staging]],
                   r2_sync_calls(calls).map { |argv| argv.first(4) })
    end
  end

  def test_backup_scans_the_whole_buckets_only_on_the_first_sync
    Dir.mktmpdir do |dir|
      calls = []
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', fake_rclone(calls))

      app.backup(force: true)
      first = r2_listed_paths(calls)
      calls.clear
      app.backup(force: true)

      assert_equal %w[kamalbackups3:my-backups kamalbackups3:my-backups/r2 kamalbackupr2:production
                      kamalbackups3:my-backups/r2], first
      assert_equal %w[kamalbackups3:my-backups kamalbackups3:my-backups/r2], r2_listed_paths(calls)
      assert_equal 1, r2_sync_calls(calls).size
    end
  end

  def test_backup_scans_the_whole_buckets_again_after_the_restic_repository_moves
    Dir.mktmpdir do |dir|
      calls = []
      below = []
      rclone = fake_tree_rclone(calls, 'kamalbackupr2:production' => ['image.png'], 'kamalbackups3:my-backups/r2' => below)
      r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone)
        .backup(force: true)
      below.replace(['restic/config', "restic/keys/#{RESTIC_KEY_ID}"])
      calls.clear
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/r2/restic', 'kamalbackups3:my-backups/r2', rclone)

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup(force: true) }

      assert_equal "#{KamalBackup::App::R2_MIRROR_FAILED}r2 destination overlaps the restic repository at my-backups/r2/restic; " \
                   'use separate prefixes', error.message
      assert_empty r2_sync_calls(calls)
    end
  end

  def test_backup_scans_the_whole_buckets_again_after_the_restic_repository_file_changes
    Dir.mktmpdir do |dir|
      calls = []
      below = []
      rclone = fake_tree_rclone(calls, 'kamalbackupr2:production' => ['image.png'], 'kamalbackups3:my-backups/r2' => below)
      repository_file = File.join(dir, 'restic-repository')
      File.write(repository_file, "s3:s3.amazonaws.com/my-backups/restic\n")
      file_env = { 'RESTIC_REPOSITORY' => nil, 'RESTIC_REPOSITORY_FILE' => repository_file }
      r2_overlap_app(dir, nil, 'kamalbackups3:my-backups/r2', rclone, file_env).backup(force: true)
      File.write(repository_file, "s3:s3.amazonaws.com/my-backups/r2/restic\n")
      below.replace(['restic/config', "restic/keys/#{RESTIC_KEY_ID}"])
      calls.clear
      app = r2_overlap_app(dir, nil, 'kamalbackups3:my-backups/r2', rclone, file_env)

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup(force: true) }

      assert_equal "#{KamalBackup::App::R2_MIRROR_FAILED}r2 destination overlaps the restic repository at my-backups/r2/restic; " \
                   'use separate prefixes', error.message
      assert_empty r2_sync_calls(calls)
    end
  end

  def test_backup_keeps_the_restic_repository_out_of_the_r2_check_record
    Dir.mktmpdir do |dir|
      app = r2_overlap_app(dir, 'rest:https://backup:hunter2@restic.example.com/app', 'kamalbackups3:my-backups/r2',
                           fake_rclone([]))

      app.backup

      refute_includes File.read(File.join(dir, 'state', 'r2_checked.json')), 'hunter2'
    end
  end

  def test_backup_r2_check_record_does_not_depend_on_the_restic_repository_password
    digests = %w[hunter2 swordfish].map do |password|
      Dir.mktmpdir do |dir|
        r2_overlap_app(dir, "rest:https://backup:#{password}@restic.example.com/app", 'kamalbackups3:my-backups/r2',
                       fake_rclone([])).backup
        JSON.parse(File.read(File.join(dir, 'state', 'r2_checked.json'))).fetch('restic_repository')
      end
    end

    assert_equal digests.first, digests.last
  end

  def test_backup_counts_the_r2_checks_against_the_sync_limit
    Dir.mktmpdir do |dir|
      calls = []
      now = 0.0
      rclone = lambda do |spec|
        calls << spec.argv
        now += 400 if spec.argv.include?('--include')
        ''
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                           'BACKUP_SCHEDULE_SECONDS' => '3600')

      app.stub(:monotonic_now, -> { now }) { app.backup }

      assert_equal 4, r2_listed_paths(calls).size
      assert_equal %w[--max-duration 200s], r2_sync_calls(calls).first[4, 2]
    end
  end

  def test_backup_stops_the_r2_mirror_when_a_listing_runs_past_the_sync_limit
    Dir.mktmpdir do |dir|
      calls = []
      rclone = lambda do |spec|
        calls << spec.argv
        raise KamalBackup::CommandTimeout, 'rclone did not finish' if spec.argv.include?('--include')

        ''
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone)

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup }

      assert_match(/r2 checks ran past their time limit/, error.message)
      assert_empty r2_sync_calls(calls)
      assert File.file?(app.config.last_backup_path)
    end
  end

  def test_backup_stops_the_r2_mirror_when_the_checks_use_up_the_sync_limit
    { 2000 => 1, 1300 => 3 }.each do |seconds, listed|
      Dir.mktmpdir do |dir|
        calls = []
        now = 0.0
        rclone = lambda do |spec|
          calls << spec.argv
          now += seconds if spec.argv.include?('--include')
          ''
        end
        app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                             'BACKUP_SCHEDULE_SECONDS' => '3600')

        error = assert_raises(KamalBackup::ConfigurationError, seconds.to_s) do
          app.stub(:monotonic_now, -> { now }) { app.backup }
        end

        assert_match(/r2 checks ran past their time limit/, error.message)
        assert_equal listed, r2_listed_paths(calls).size
        assert_empty r2_sync_calls(calls)
        assert File.file?(app.config.last_backup_path)
        refute File.exist?(File.join(dir, 'state', 'r2_checked.json'))
      end
    end
  end

  def test_backup_finishes_the_first_full_check_past_the_sync_limit_and_syncs_next_time
    Dir.mktmpdir do |dir|
      calls = []
      now = 0.0
      rclone = lambda do |spec|
        calls << spec.argv
        now += spec.argv.include?('--max-depth') ? 100 : 1700 if spec.argv.include?('--include')
        ''
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                           'BACKUP_SCHEDULE_SECONDS' => '3600')

      error = assert_raises(KamalBackup::ConfigurationError) { app.stub(:monotonic_now, -> { now }) { app.backup } }

      assert_match(/first full check of both buckets finished after the sync limit/, error.message)
      assert_equal 4, r2_listed_paths(calls).size
      assert_empty r2_sync_calls(calls)
      calls.clear

      app.stub(:monotonic_now, -> { now }) { app.backup(force: true) }

      assert_equal 2, r2_listed_paths(calls).size
      assert_equal %w[--max-duration 1600s], r2_sync_calls(calls).first[4, 2]
    end
  end

  def test_backup_beside_a_repository_off_s3_records_before_naming_a_missing_restic_s3_secret
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      File.write(db, '')
      path = File.join(dir, 'kamal-backup.yml')
      File.write(path, <<~YAML)
        restic:
          s3:
            access_key_id:
              secret: BACKUP_AWS_ACCESS_KEY_ID
            secret_access_key:
              secret: BACKUP_AWS_SECRET_ACCESS_KEY
        r2:
          endpoint: https://account.r2.cloudflarestorage.com
          bucket: production
          access_key_id:
            secret: R2_ACCESS_KEY_ID
          secret_access_key:
            secret: R2_SECRET_ACCESS_KEY
          destination: my-backups/r2
          region: eu-central-1
      YAML
      config = KamalBackup::Config.new(
        env: base_env('RESTIC_REPOSITORY' => 'b2:my-backups:restic', 'SQLITE_DATABASE_PATH' => db, 'BACKUP_PATHS' => dir,
                      'KAMAL_BACKUP_STATE_DIR' => File.join(dir, 'state'), 'R2_ACCESS_KEY_ID' => 'r2-id',
                      'R2_SECRET_ACCESS_KEY' => 'r2-secret'),
        config_paths: [path], load_project_defaults: false
      )
      calls = []
      app = KamalBackup::App.new(config: config, restic: FakeRestic.new, database: FakeDatabase.new,
                                 rclone: ->(spec) { calls << spec })

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup }

      assert_equal "#{KamalBackup::App::R2_MIRROR_FAILED}restic.s3 requires missing secret BACKUP_AWS_ACCESS_KEY_ID, " \
                   'BACKUP_AWS_SECRET_ACCESS_KEY', error.message
      assert_empty calls
      assert File.file?(app.config.last_backup_path)
    end
  end

  def test_backup_requires_r2_credentials_from_the_config_or_the_env
    Dir.mktmpdir do |dir|
      calls = []
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2',
                           ->(spec) { calls << spec }, 'RCLONE_CONFIG_KAMALBACKUPR2_ACCESS_KEY_ID' => nil)

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup }

      assert_match(/r2 sync requires RCLONE_CONFIG_KAMALBACKUPR2_ACCESS_KEY_ID/, error.message)
      assert_empty calls
    end
  end

  def test_validate_checks_the_r2_destination_without_syncing
    Dir.mktmpdir do |dir|
      calls = []
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/restic',
                           fake_rclone(calls, 'my-backups/restic' => ['config', "keys/#{RESTIC_KEY_ID}"]))

      error = assert_raises(KamalBackup::ConfigurationError) { app.validate }

      assert_match(/overlaps the restic repository/, error.message)
      assert r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2',
                            fake_rclone(calls)).validate
      assert_empty r2_sync_calls(calls)
      refute(calls.any? { |argv| argv.include?('config') && !argv.include?('/config') })
    end
  end

  def test_validate_stops_the_r2_checks_at_the_sync_limit
    Dir.mktmpdir do |dir|
      calls = []
      now = 0.0
      rclone = lambda do |spec|
        calls << spec.argv
        now += 2000 if spec.argv.include?('--include')
        ''
      end
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2', rclone,
                           'BACKUP_SCHEDULE_SECONDS' => '3600')

      error = assert_raises(KamalBackup::ConfigurationError) { app.stub(:monotonic_now, -> { now }) { app.validate } }

      assert_equal 'r2 checks ran past their time limit, half the backup schedule; set a longer backup.schedule', error.message
      assert_equal 1, r2_listed_paths(calls).size
    end
  end

  def test_backup_validates_an_r2_destination_set_in_the_environment
    %w[kamalbackups3:my-backups kamalbackups3:my-backups/ kamalbackups3:my-backups/../x other:my-backups/r2].each do |destination|
      Dir.mktmpdir do |dir|
        calls = []
        app = r2_overlap_app(dir, 's3:s3.amazonaws.com/elsewhere/restic', destination, ->(spec) { calls << spec })

        error = assert_raises(KamalBackup::ConfigurationError, destination) { app.backup }

        assert_match(%r{R2_SYNC_DESTINATION must be kamalbackups3:bucket/prefix}, error.message)
        assert_empty calls
      end
    end
  end

  def test_backup_names_a_missing_r2_secret_before_running_rclone
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      File.write(db, '')
      path = File.join(dir, 'kamal-backup.yml')
      File.write(path, <<~YAML)
        r2:
          endpoint: https://account.r2.cloudflarestorage.com
          bucket: production
          access_key_id:
            secret: R2_ACCESS_KEY_ID
          secret_access_key:
            secret: R2_SECRET_ACCESS_KEY
          destination: my-backups/r2
          region: eu-central-1
      YAML
      config = KamalBackup::Config.new(
        env: base_env('SQLITE_DATABASE_PATH' => db, 'BACKUP_PATHS' => dir,
                      'KAMAL_BACKUP_STATE_DIR' => File.join(dir, 'state'), 'R2_SECRET_ACCESS_KEY' => 'r2-secret'),
        config_paths: [path], load_project_defaults: false
      )
      calls = []
      app = KamalBackup::App.new(config: config, restic: FakeRestic.new, database: FakeDatabase.new,
                                 rclone: ->(spec) { calls << spec })

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup }

      assert_equal "#{KamalBackup::App::R2_MIRROR_FAILED}r2 requires missing secret R2_ACCESS_KEY_ID", error.message
      assert_empty calls
      assert File.file?(app.config.last_backup_path)
    end
  end

  def test_backup_syncs_r2_next_to_the_restic_repository
    Dir.mktmpdir do |dir|
      calls = []
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/my-backups/restic', 'kamalbackups3:my-backups/r2-production',
                           fake_rclone(calls, 'my-backups/restic' => ['config', "keys/#{RESTIC_KEY_ID}"]))

      app.backup

      assert_equal 1, r2_sync_calls(calls).size
    end
  end

  def test_backup_scans_the_whole_buckets_again_after_the_destination_moves
    Dir.mktmpdir do |dir|
      calls = []
      rclone = fake_tree_rclone(calls, 'kamalbackupr2:production' => ['image.png'],
                                       'kamalbackups3:my-backups/apps' => ['restic/config', "restic/keys/#{RESTIC_KEY_ID}"])
      r2_overlap_app(dir, 's3:s3.amazonaws.com/elsewhere/restic', 'kamalbackups3:my-backups/r2', rclone).backup(force: true)
      calls.clear
      app = r2_overlap_app(dir, 's3:s3.amazonaws.com/elsewhere/restic', 'kamalbackups3:my-backups/apps', rclone)

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup(force: true) }

      assert_match(%r{overlaps the restic repository at my-backups/apps/restic}, error.message)
      assert_empty r2_sync_calls(calls)
    end
  end

  def test_backup_validates_an_r2_source_set_in_the_environment
    %w[kamalbackupr2: kamalbackupr2:production/uploads kamalbackups3:production].each do |source|
      Dir.mktmpdir do |dir|
        calls = []
        app = r2_overlap_app(dir, 's3:s3.amazonaws.com/elsewhere/restic', 'kamalbackups3:my-backups/r2',
                             ->(spec) { calls << spec }, 'R2_SYNC_SOURCE' => source)

        error = assert_raises(KamalBackup::ConfigurationError, source) { app.backup }

        assert_match(/R2_SYNC_SOURCE must be kamalbackupr2:bucket/, error.message)
        assert_empty calls
      end
    end
  end

  def test_backup_checks_r2_through_the_rclone_command
    repository_below = { 'tree' => { 'kamalbackups3:my-backups/r2' => ['restic/config', "restic/keys/#{RESTIC_KEY_ID}"] } }
    {
      repository_below => [KamalBackup::ConfigurationError, %r{overlaps the restic repository at my-backups/r2/restic}],
      { 'any' => { 'kamalbackups3:my-backups/r2' => ['image.png'] } } =>
        [KamalBackup::ConfigurationError, /lists no objects but the mirror/],
      { 'fail' => 'kamalbackups3:my-backups' } => [KamalBackup::CommandError, /AccessDenied/]
    }.each do |scenario, (error_class, message)|
      Dir.mktmpdir do |dir|
        log = with_rclone_command(dir, scenario) do
          error = assert_raises(error_class, message.source) { r2_command_app(dir).backup }
          assert_match message, error.message
        end

        refute(log.any? { |line| line.start_with?('sync ') })
        next unless scenario.equal?(repository_below)

        assert_includes log, 'lsf -R --files-only --max-depth 2 --include /config --include /keys/* kamalbackups3:my-backups'
        assert_includes log, 'lsf -R --files-only --include config --include keys/* kamalbackups3:my-backups/r2'
      end
    end
  end

  def test_backup_syncs_r2_through_the_rclone_command_and_redacts_its_output
    Dir.mktmpdir do |dir|
      scenario = { 'any' => { 'kamalbackupr2:production' => ['image.png'] } }
      log = with_rclone_command(dir, scenario) { r2_command_app(dir).backup }
      assert_equal(1, log.count { |line| line.start_with?('sync kamalbackupr2:production kamalbackups3:my-backups/r2 ') })

      with_rclone_command(dir, scenario.merge('sync_exit' => 1)) do
        error = assert_raises(KamalBackup::CommandError) { r2_command_app(dir).backup(force: true) }
        assert_match(/rclone sync failed \(1\)/, error.message)
        refute_includes error.message, 'r2-secret-value'
      end
    end
  end

  def test_backup_stops_a_hung_r2_listing_at_the_sync_limit
    Dir.mktmpdir do |dir|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      log = with_rclone_command(dir, 'sleep' => 30) do
        error = assert_raises(KamalBackup::ConfigurationError) do
          r2_command_app(dir, 'BACKUP_SCHEDULE_SECONDS' => '2').backup
        end
        assert_match(/r2 checks ran past their time limit/, error.message)
      end

      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
      refute(log.any? { |line| line.start_with?('sync ') })
    end
  end

  def test_backup_skips_when_last_backup_is_not_due
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      state = File.join(dir, 'state')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      FileUtils.mkdir_p(state)
      File.write(
        File.join(state, 'last_backup.json'),
        JSON.pretty_generate(
          status: 'ok',
          finished_at: Time.now.utc.iso8601
        )
      )
      restic = FakeRestic.new
      database = FakeDatabase.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'KAMAL_BACKUP_STATE_DIR' => state,
          'BACKUP_SCHEDULE_SECONDS' => '86400'
        ),
        restic: restic,
        database: database
      )

      result = app.backup

      assert_equal 'skipped', result.fetch(:status)
      assert_equal 'not_due', result.fetch(:reason)
      assert_equal 'kamal-backup backup --force', result.fetch(:force_command)
      assert_equal 0, restic.ensure_repository_calls
      assert_equal 0, database.backup_calls.size
      assert_equal 0, restic.backup_path_calls.size
    end
  end

  def test_backup_skips_when_disabled
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      state = File.join(dir, 'state')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      FileUtils.mkdir_p(state)
      restic = FakeRestic.new
      database = FakeDatabase.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'KAMAL_BACKUP_STATE_DIR' => state,
          'BACKUP_ENABLED' => 'false'
        ),
        restic: restic,
        database: database
      )

      result = app.backup

      assert_equal 'skipped', result.fetch(:status)
      assert_equal 'disabled', result.fetch(:reason)
      assert_equal 0, restic.ensure_repository_calls
      assert_equal 0, database.backup_calls.size
      assert_equal 0, restic.backup_path_calls.size
    end
  end

  def test_backup_force_overrides_disabled
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      state = File.join(dir, 'state')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      FileUtils.mkdir_p(state)
      restic = FakeRestic.new
      database = FakeDatabase.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'KAMAL_BACKUP_STATE_DIR' => state,
          'BACKUP_ENABLED' => 'false'
        ),
        restic: restic,
        database: database
      )

      result = app.backup(force: true)

      assert_equal 'backup_result', result.fetch(:kind)
      assert_equal 1, database.backup_calls.size
    end
  end

  def test_backup_force_runs_even_when_last_backup_is_not_due
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      state = File.join(dir, 'state')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      FileUtils.mkdir_p(state)
      File.write(
        File.join(state, 'last_backup.json'),
        JSON.pretty_generate(
          status: 'ok',
          finished_at: Time.now.utc.iso8601
        )
      )
      restic = FakeRestic.new
      database = FakeDatabase.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'KAMAL_BACKUP_STATE_DIR' => state,
          'BACKUP_SCHEDULE_SECONDS' => '86400'
        ),
        restic: restic,
        database: database
      )

      result = app.backup(force: true)

      assert_equal 'ok', result.fetch(:status)
      assert_equal 1, restic.ensure_repository_calls
      assert_equal 1, database.backup_calls.size
      assert_equal 1, restic.backup_path_calls.size
    end
  end

  def test_backup_fails_when_fresh_snapshots_are_missing
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      restic = FakeRestic.new
      restic.snapshot_time = (Time.now.utc - 60).iso8601
      database = FakeDatabase.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: restic,
        database: database
      )

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup }

      assert_includes error.message, 'backup did not create a fresh database snapshot'
    end
  end

  def test_failed_database_dump_stops_the_run_before_files_and_retention
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      restic = FakeRestic.new
      database = FakeDatabase.new
      dump_error = KamalBackup::CommandError.new(
        'command failed (1): restic backup', command: nil, status: 1, stderr: 'Error 2013: Lost connection'
      )
      database.define_singleton_method(:backup) { |_restic| raise dump_error }

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'KAMAL_BACKUP_STATE_DIR' => File.join(dir, 'state')
        ),
        restic: restic,
        database: database
      )

      error = assert_raises(KamalBackup::CommandError) { app.backup(force: true) }

      assert_equal 'database backup failed for app: command failed (1): restic backup', error.message
      assert_equal 1, error.status
      assert_equal 'Error 2013: Lost connection', error.stderr
      assert_empty restic.backup_path_calls
      assert_equal 0, restic.prune_calls
      refute_path_exists app.config.last_backup_path
    end
  end

  def test_backup_can_skip_forget_for_append_only_repositories
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      restic = FakeRestic.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'RESTIC_FORGET_AFTER_BACKUP' => 'false'
        ),
        restic: restic,
        database: FakeDatabase.new
      )

      app.backup

      assert_equal 0, restic.prune_calls
    end
  end

  def test_backup_can_run_restic_check_after_success
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      restic = FakeRestic.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'RESTIC_CHECK_AFTER_BACKUP' => 'true'
        ),
        restic: restic,
        database: FakeDatabase.new
      )

      app.backup

      assert_equal 1, restic.check_calls
    end
  end

  def test_prune_applies_retention_without_requiring_paths_to_exist
    Dir.mktmpdir do |dir|
      restic = FakeRestic.new
      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => File.join(dir, 'missing.sqlite3'),
          'BACKUP_PATHS' => File.join(dir, 'missing-storage')
        ),
        restic: restic,
        database: FakeDatabase.new
      )

      result = app.prune

      assert_equal 1, restic.prune_calls
      assert_equal "pruned\n", result.first.stdout
    end
  end

  def test_prune_does_not_require_restic_s3_secrets
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'kamal-backup.yml')
      File.write(path, <<~YAML)
        restic:
          s3:
            access_key_id:
              secret: BACKUP_AWS_ACCESS_KEY_ID
            secret_access_key:
              secret: BACKUP_AWS_SECRET_ACCESS_KEY
      YAML
      config = KamalBackup::Config.new(
        env: base_env('DATABASE_ADAPTER' => 'sqlite', 'SQLITE_DATABASE_PATH' => File.join(dir, 'app.sqlite3'),
                      'BACKUP_PATHS' => dir, 'RESTIC_REPOSITORY' => 's3:s3.amazonaws.com/my-backups/restic'),
        config_paths: [path], load_project_defaults: false
      )
      restic = FakeRestic.new
      app = KamalBackup::App.new(config: config, restic: restic, database: FakeDatabase.new)

      app.prune

      assert_equal 1, restic.prune_calls
    end
  end

  def test_disabled_backup_does_not_require_restic_s3_secrets
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'kamal-backup.yml')
      File.write(path, <<~YAML)
        restic:
          s3:
            access_key_id:
              secret: BACKUP_AWS_ACCESS_KEY_ID
            secret_access_key:
              secret: BACKUP_AWS_SECRET_ACCESS_KEY
      YAML
      db = File.join(dir, 'app.sqlite3')
      File.write(db, '')
      config = KamalBackup::Config.new(
        env: base_env('DATABASE_ADAPTER' => 'sqlite', 'SQLITE_DATABASE_PATH' => db, 'BACKUP_PATHS' => dir,
                      'KAMAL_BACKUP_STATE_DIR' => File.join(dir, 'state'), 'BACKUP_ENABLED' => 'false',
                      'RESTIC_REPOSITORY' => 's3:s3.amazonaws.com/my-backups/restic'),
        config_paths: [path], load_project_defaults: false
      )
      app = KamalBackup::App.new(config: config, restic: FakeRestic.new, database: FakeDatabase.new)

      assert_equal 'disabled', app.backup.fetch(:reason)

      error = assert_raises(KamalBackup::ConfigurationError) { app.backup(force: true) }
      assert_equal 'restic.s3 requires missing secret BACKUP_AWS_ACCESS_KEY_ID, BACKUP_AWS_SECRET_ACCESS_KEY',
                   error.message
    end
  end

  def test_validate_on_a_disabled_accessory_does_not_require_restic_s3_or_r2_secrets
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'kamal-backup.yml')
      File.write(path, <<~YAML)
        restic:
          s3:
            access_key_id:
              secret: BACKUP_AWS_ACCESS_KEY_ID
            secret_access_key:
              secret: BACKUP_AWS_SECRET_ACCESS_KEY
        r2:
          endpoint: https://account.r2.cloudflarestorage.com
          bucket: production
          access_key_id:
            secret: R2_ACCESS_KEY_ID
          secret_access_key:
            secret: R2_SECRET_ACCESS_KEY
          destination: my-backups/r2
          region: eu-central-1
      YAML
      db = File.join(dir, 'app.sqlite3')
      File.write(db, '')
      env = base_env('DATABASE_ADAPTER' => 'sqlite', 'SQLITE_DATABASE_PATH' => db, 'BACKUP_PATHS' => dir,
                     'KAMAL_BACKUP_STATE_DIR' => File.join(dir, 'state'),
                     'RESTIC_REPOSITORY' => 's3:s3.amazonaws.com/my-backups/restic')
      app = lambda do |extra|
        config = KamalBackup::Config.new(env: env.merge(extra), config_paths: [path], load_project_defaults: false)
        KamalBackup::App.new(config: config, restic: FakeRestic.new, database: FakeDatabase.new)
      end

      assert app.call('BACKUP_ENABLED' => 'false').validate

      error = assert_raises(KamalBackup::ConfigurationError) { app.call({}).validate }
      assert_equal 'restic.s3 requires missing secret BACKUP_AWS_ACCESS_KEY_ID, BACKUP_AWS_SECRET_ACCESS_KEY',
                   error.message
    end
  end

  def test_unlock_clears_stale_repository_locks
    Dir.mktmpdir do |dir|
      restic = FakeRestic.new
      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => File.join(dir, 'missing.sqlite3'),
          'BACKUP_PATHS' => File.join(dir, 'missing-storage')
        ),
        restic: restic,
        database: FakeDatabase.new
      )

      result = app.unlock

      assert_equal 1, restic.unlock_calls
      assert_equal "unlocked\n", result
    end
  end

  def test_backup_runs_each_configured_database_and_file_group
    Dir.mktmpdir do |dir|
      storage = File.join(dir, 'storage')
      uploads = File.join(dir, 'uploads')
      FileUtils.mkdir_p(storage)
      FileUtils.mkdir_p(uploads)
      config_dir = File.join(dir, 'config')
      FileUtils.mkdir_p(config_dir)
      File.write(
        File.join(config_dir, 'kamal-backup.yml'),
        <<~YAML
          app: multi
          databases:
            - name: app
              adapter: postgres
              url: postgres://multi@postgres:5432/multi_production
            - name: queue
              adapter: postgres
              url: postgres://multi@postgres:5432/multi_queue_production
          paths:
            - #{storage}
            - #{uploads}
          restic:
            repository: /tmp/restic-repo
            password: restic-secret
        YAML
      )

      restic = FakeRestic.new
      app_database = FakeDatabase.new(adapter_name: 'postgres', database_name: 'app')
      queue_database = FakeDatabase.new(adapter_name: 'postgres', database_name: 'queue')
      app = KamalBackup::App.new(
        config: KamalBackup::Config.new(env: {}, cwd: dir, load_project_defaults: false),
        restic: restic,
        database: [app_database, queue_database]
      )

      app.backup

      assert_equal 1, app_database.backup_calls.size
      assert_equal 1, queue_database.backup_calls.size
      assert_equal 1, restic.backup_path_calls.size
      assert_equal [storage, uploads], restic.backup_path_calls.first.fetch(:paths)
      assert_includes restic.backup_path_calls.first.fetch(:tags), 'type:files'
    end
  end

  def test_restore_to_local_machine_restores_database_and_replaces_backup_paths
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_development.sqlite3')
      source_files = '/data/storage'
      files = File.join(dir, 'storage')
      old_file = File.join(files, 'old.txt')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      File.write(old_file, 'stale')

      restic = FakeRestic.new
      restic.stage_file('latest-files-snapshot', File.join(source_files, 'hello.txt'), 'hello from backup')
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'LOCAL_RESTORE_SOURCE_PATHS' => source_files
        ),
        restic: restic,
        database: database
      )

      result = app.restore_to_local_machine('latest')

      assert_equal [['type:files'], ['type:database', 'database:app', 'adapter:sqlite']], restic.latest_snapshot_calls
      assert_equal [{ snapshot: 'latest-database-snapshot', adapter: 'sqlite', database_name: 'app' }],
                   restic.database_file_calls
      assert_equal 1, database.current_restore_calls.size
      assert_equal 'latest-database-snapshot', database.current_restore_calls.first.fetch(:snapshot)
      assert_equal 1, restic.restore_snapshot_calls.size
      assert_equal 'latest-files-snapshot', restic.restore_snapshot_calls.first.fetch(:snapshot)
      refute_equal File.expand_path(files), restic.restore_snapshot_calls.first.fetch(:target)
      assert_equal 1, result.fetch(:schema_version)
      assert_equal 'restore_result', result.fetch(:kind)
      assert_equal 'local', result.fetch(:scope)
      assert_equal 'hello from backup', File.read(File.join(files, 'hello.txt'))
      refute File.exist?(old_file)
    end
  end

  def test_restore_to_production_replaces_live_paths
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_production.sqlite3')
      files = File.join(dir, 'storage')
      old_file = File.join(files, 'old.txt')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      File.write(old_file, 'stale')
      target_identity = [File.stat(files).dev, File.stat(files).ino]

      restic = FakeRestic.new
      restic.stage_file('latest-files-snapshot', File.join(files, 'hello.txt'), 'hello from production backup')
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: restic,
        database: database
      )

      result = app.restore_to_production('latest')

      assert_equal 1, result.fetch(:schema_version)
      assert_equal 'restore_result', result.fetch(:kind)
      assert_equal 'production', result.fetch(:scope)
      assert_equal 1, database.current_restore_calls.size
      assert_equal 'hello from production backup', File.read(File.join(files, 'hello.txt'))
      refute File.exist?(old_file)
      assert_equal target_identity, [File.stat(files).dev, File.stat(files).ino]
    end
  end

  def test_restore_to_production_replaces_a_configured_file
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_production.sqlite3')
      file = File.join(dir, 'manifest.json')
      File.write(db, '')
      File.write(file, 'stale')

      restic = FakeRestic.new
      restic.stage_file('latest-files-snapshot', file, 'restored')
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => file
        ),
        restic: restic,
        database: database
      )

      app.restore_to_production('latest')

      assert_equal 'restored', File.read(file)
      assert_equal 1, database.current_restore_calls.size
    end
  end

  def test_file_restore_reports_an_unwritable_file_target
    Dir.mktmpdir do |dir|
      target = File.join(dir, 'manifest.json')
      source_path = '/data/manifest.json'
      stage_dir = File.join(dir, 'stage')
      source = File.join(stage_dir, source_path.sub(%r{\A/+}, ''))
      FileUtils.mkdir_p(File.dirname(source))
      File.write(source, 'restored')
      File.write(target, 'stale')
      app = KamalBackup::App.new(env: base_env)

      error = FileUtils.stub(:remove_entry, ->(*) { raise Errno::EROFS, target }) do
        assert_raises(KamalBackup::ConfigurationError) do
          app.send(:replace_target_path, stage_dir, source_path, target)
        end
      end

      assert_includes error.message, 'target must be writable'
    end
  end

  def test_file_restore_preflight_reports_an_unwritable_directory_target
    Dir.mktmpdir do |dir|
      target = File.join(dir, 'storage')
      FileUtils.mkdir_p(target)
      app = KamalBackup::App.new(env: base_env)

      error = Dir.stub(:mktmpdir, ->(*) { raise Errno::EROFS, target }) do
        assert_raises(KamalBackup::ConfigurationError) do
          app.send(:ensure_writable_restore_target, target)
        end
      end

      assert_includes error.message, 'target must be writable'
    end
  end

  def test_restore_to_production_preserves_sqlite_database_inside_file_backup_path
    Dir.mktmpdir do |dir|
      files = File.join(dir, 'storage')
      db = File.join(files, 'app_production.sqlite3')
      FileUtils.mkdir_p(files)
      File.write(db, 'live')

      restic = FakeRestic.new
      restic.stage_file('latest-files-snapshot', File.join(files, 'hello.txt'), 'restored file')
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      database.define_singleton_method(:restore_to_current) do |_restic, _snapshot, _filename|
        FileUtils.mkdir_p(File.dirname(db))
        File.write(db, 'restored database')
      end

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: restic,
        database: database
      )

      app.restore_to_production('latest')

      assert_equal 'restored database', File.read(db)
      assert_equal 'restored file', File.read(File.join(files, 'hello.txt'))
    end
  end

  def test_restore_to_local_machine_preserves_sqlite_database_inside_file_backup_path
    Dir.mktmpdir do |dir|
      source_files = '/data/storage'
      files = File.join(dir, 'storage')
      db = File.join(files, 'app_development.sqlite3')
      FileUtils.mkdir_p(files)
      File.write(db, 'live')

      restic = FakeRestic.new
      restic.stage_file('latest-files-snapshot', File.join(source_files, 'hello.txt'), 'restored file')
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      database.define_singleton_method(:restore_to_current) do |_restic, _snapshot, _filename|
        FileUtils.mkdir_p(File.dirname(db))
        File.write(db, 'restored database')
      end

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'LOCAL_RESTORE_SOURCE_PATHS' => source_files
        ),
        restic: restic,
        database: database
      )

      app.restore_to_local_machine('latest')

      assert_equal 'restored database', File.read(db)
      assert_equal 'restored file', File.read(File.join(files, 'hello.txt'))
    end
  end

  def test_drill_on_local_machine_preserves_sqlite_database_inside_file_backup_path
    Dir.mktmpdir do |dir|
      source_files = '/data/storage'
      files = File.join(dir, 'storage')
      db = File.join(files, 'app_development.sqlite3')
      state = File.join(dir, 'state')
      FileUtils.mkdir_p(files)
      File.write(db, 'live')

      restic = FakeRestic.new
      restic.stage_file('latest-files-snapshot', File.join(source_files, 'hello.txt'), 'restored file')
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      database.define_singleton_method(:restore_to_current) do |_restic, _snapshot, _filename|
        FileUtils.mkdir_p(File.dirname(db))
        File.write(db, 'restored database')
      end

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'LOCAL_RESTORE_SOURCE_PATHS' => source_files,
          'KAMAL_BACKUP_STATE_DIR' => state
        ),
        restic: restic,
        database: database
      )

      result = app.drill_on_local_machine('latest')

      assert_equal 'ok', result.fetch(:status)
      assert_equal 'restored database', File.read(db)
      assert_equal 'restored file', File.read(File.join(files, 'hello.txt'))
      assert_equal [['type:files'], ['type:database', 'database:app', 'adapter:sqlite']],
                   restic.latest_snapshot_calls
    end
  end

  def test_restore_to_local_machine_skips_file_restore_for_database_only_backups
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_development.sqlite3')
      File.write(db, '')

      restic = FakeRestic.new
      restic.files_snapshot = nil
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => ''
        ),
        restic: restic,
        database: database
      )

      result = app.restore_to_local_machine('latest')

      assert_equal 1, database.current_restore_calls.size
      assert_equal 'latest-database-snapshot', database.current_restore_calls.first.fetch(:snapshot)
      assert_empty restic.restore_snapshot_calls
      assert_nil result.fetch(:files)
      assert_equal 'restore_result', result.fetch(:kind)
      assert_equal [['type:database', 'database:app', 'adapter:sqlite']], restic.latest_snapshot_calls
    end
  end

  def test_restore_to_production_skips_file_restore_for_database_only_backups
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_production.sqlite3')
      File.write(db, '')

      restic = FakeRestic.new
      restic.files_snapshot = nil
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => ''
        ),
        restic: restic,
        database: database
      )

      result = app.restore_to_production('latest')

      assert_equal 1, database.current_restore_calls.size
      assert_empty restic.restore_snapshot_calls
      assert_nil result.fetch(:files)
      assert_equal 'production', result.fetch(:scope)
      assert_equal [['type:database', 'database:app', 'adapter:sqlite']], restic.latest_snapshot_calls
    end
  end

  def test_drill_on_local_machine_skips_file_restore_for_database_only_backups
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_development.sqlite3')
      state = File.join(dir, 'state')
      File.write(db, '')

      restic = FakeRestic.new
      restic.files_snapshot = nil
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => '',
          'KAMAL_BACKUP_STATE_DIR' => state
        ),
        restic: restic,
        database: database
      )

      result = app.drill_on_local_machine('latest')

      assert_equal 'ok', result.fetch(:status)
      assert_equal 1, database.current_restore_calls.size
      assert_empty restic.restore_snapshot_calls
      assert_nil result.fetch(:files)
      assert_equal [['type:database', 'database:app', 'adapter:sqlite']], restic.latest_snapshot_calls
    end
  end

  def test_drill_on_production_skips_file_restore_for_database_only_backups
    Dir.mktmpdir do |dir|
      target = File.join(dir, 'restored-files')
      state = File.join(dir, 'state')
      restic = FakeRestic.new
      restic.files_snapshot = nil
      database = FakeDatabase.new(adapter_name: 'postgres')

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'postgres',
          'DATABASE_URL' => 'postgres://app@db/app_production',
          'BACKUP_PATHS' => '',
          'KAMAL_BACKUP_STATE_DIR' => state
        ),
        restic: restic,
        database: database
      )

      result = app.drill_on_production(
        'latest',
        database_name: 'app_restore_20260711',
        file_target: target
      )

      assert_equal 'ok', result.fetch(:status)
      assert_equal 1, database.scratch_restore_calls.size
      assert_empty restic.restore_snapshot_calls
      assert_nil result.fetch(:files)
      assert_equal [['type:database', 'database:app', 'adapter:postgres']], restic.latest_snapshot_calls
    end
  end

  def test_restore_to_production_rejects_a_missing_file_snapshot_before_restoring_the_database
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_production.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      restic = FakeRestic.new
      restic.files_snapshot = nil
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: restic,
        database: database
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.restore_to_production('latest')
      end

      assert_includes error.message, 'no restic snapshot found for type:files'
      assert_empty database.current_restore_calls
    end
  end

  def test_restore_to_production_with_a_file_snapshot_id_restores_the_database_from_the_same_backup
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_production.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      restic = FakeRestic.new
      restic.snapshot_list = two_backup_runs
      restic.stage_file('files-1', File.join(files, 'hello.txt'), 'older backup')
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      app = KamalBackup::App.new(
        env: base_env('DATABASE_ADAPTER' => 'sqlite', 'SQLITE_DATABASE_PATH' => db, 'BACKUP_PATHS' => files),
        restic: restic,
        database: database
      )

      result = app.restore_to_production('files-1')

      assert_equal 'files-1', result.fetch(:files).fetch(:snapshot)
      assert_equal 'database-1', database.current_restore_calls.first.fetch(:snapshot)
      assert_equal 'older backup', File.read(File.join(files, 'hello.txt'))
      assert_empty restic.latest_snapshot_calls
    end
  end

  def test_drill_on_production_with_a_database_snapshot_id_restores_files_from_the_same_backup
    Dir.mktmpdir do |dir|
      restic = FakeRestic.new
      restic.snapshot_list = two_backup_runs
      database = FakeDatabase.new(adapter_name: 'postgres')
      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'postgres',
          'DATABASE_URL' => 'postgres://app@db/app_production',
          'KAMAL_BACKUP_STATE_DIR' => File.join(dir, 'state')
        ),
        restic: restic,
        database: database
      )

      result = app.drill_on_production('database-1', database_name: 'app_restore',
                                                     file_target: File.join(dir, 'restored-files'))

      assert_equal 'ok', result.fetch(:status)
      assert_equal 'files-1', result.fetch(:files).fetch(:snapshot)
      assert_equal 'pg-database-1', database.scratch_restore_calls.first.fetch(:snapshot)
    end
  end

  def test_restore_with_a_database_snapshot_id_rejects_a_backup_without_a_file_snapshot
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_production.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      restic = FakeRestic.new
      # The first run's file backup failed, so its database snapshot stands alone.
      restic.snapshot_list = two_backup_runs.reject { |snapshot| snapshot['short_id'] == 'files-1' }
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      app = KamalBackup::App.new(
        env: base_env('DATABASE_ADAPTER' => 'sqlite', 'SQLITE_DATABASE_PATH' => db, 'BACKUP_PATHS' => files),
        restic: restic,
        database: database
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.restore_to_production('database-1')
      end

      assert_includes error.message, 'the backup containing snapshot database-1 has no snapshot for type:files'
      assert_empty database.current_restore_calls
    end
  end

  def test_restore_rejects_an_unknown_snapshot_id
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_production.sqlite3')
      File.write(db, '')

      restic = FakeRestic.new
      restic.snapshot_list = two_backup_runs
      app = KamalBackup::App.new(
        env: base_env('DATABASE_ADAPTER' => 'sqlite', 'SQLITE_DATABASE_PATH' => db, 'BACKUP_PATHS' => ''),
        restic: restic,
        database: FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.restore_to_production('deadbeef')
      end

      assert_includes error.message, 'no restic snapshot found for deadbeef'
    end
  end

  def test_drill_on_production_restores_scratch_targets_and_records_success
    Dir.mktmpdir do |dir|
      target = File.join(dir, 'restored-files')
      state = File.join(dir, 'state')
      restic = FakeRestic.new
      database = FakeDatabase.new(adapter_name: 'postgres')

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'postgres',
          'DATABASE_URL' => 'postgres://app@db/app_production',
          'KAMAL_BACKUP_STATE_DIR' => state
        ),
        restic: restic,
        database: database
      )

      result = app.drill_on_production(
        'latest',
        database_name: 'app_restore_20260423',
        file_target: target,
        check_command: 'printf verified'
      )

      assert_equal 'ok', result.fetch(:status)
      assert_equal 1, result.fetch(:schema_version)
      assert_equal 'drill_result', result.fetch(:kind)
      assert_equal 'production', result.fetch(:scope)
      assert_equal 'latest-database-snapshot', result.fetch(:databases).first.fetch(:snapshot)
      assert_equal 'postgres', result.fetch(:databases).first.fetch(:adapter)
      assert_equal File.expand_path(target), result.fetch(:files).fetch(:target)
      assert_equal 'ok', result.fetch(:check).fetch(:status)
      assert_equal 'verified', result.fetch(:check).fetch(:output)
      assert_equal 1, database.scratch_restore_calls.size
      assert_equal 'app_restore_20260423', database.scratch_restore_calls.first.fetch(:target)
      assert File.file?(File.join(state, 'last_restore_drill.json'))
    end
  end

  def test_drill_on_local_machine_marks_failed_checks_and_persists_the_result
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_development.sqlite3')
      source_files = '/data/storage'
      files = File.join(dir, 'storage')
      state = File.join(dir, 'state')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      restic = FakeRestic.new
      restic.stage_file('latest-files-snapshot', File.join(source_files, 'hello.txt'), 'hello from backup')
      database = FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files,
          'LOCAL_RESTORE_SOURCE_PATHS' => source_files,
          'KAMAL_BACKUP_STATE_DIR' => state
        ),
        restic: restic,
        database: database
      )

      result = app.drill_on_local_machine('latest', check_command: 'exit 1')
      persisted = JSON.parse(File.read(File.join(state, 'last_restore_drill.json')))

      assert_equal 'failed', result.fetch(:status)
      assert_equal 1, result.fetch(:schema_version)
      assert_equal 'drill_result', result.fetch(:kind)
      assert_equal 'local', result.fetch(:scope)
      assert_equal 'failed', result.fetch(:check).fetch(:status)
      assert_includes result.fetch(:error), 'command failed'
      assert_equal 'failed', persisted.fetch('status')
      assert_equal 'failed', persisted.fetch('check').fetch('status')
    end
  end

  def test_restore_to_local_machine_reports_missing_restic_before_running
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app_development.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        database: FakeDatabase.new(adapter_name: 'sqlite', current_target_identifier: db)
      )

      error = KamalBackup::Command.stub(:available?, false) do
        assert_raises(KamalBackup::ConfigurationError) do
          app.restore_to_local_machine('latest')
        end
      end

      assert_includes error.message, 'restic is required on PATH'
    end
  end

  def test_dump_database_writes_to_the_output_path
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      output = File.join(dir, 'out.sqlite3')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      restic = FakeRestic.new
      restic.database_file_path = 'databases/test-app/app/sqlite.sqlite3'

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: restic,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      result = app.dump_database(snapshot: 'latest', output_path: output)

      assert_equal 'latest-database-snapshot', result.fetch(:snapshot)
      assert_equal 'databases/test-app/app/sqlite.sqlite3', result.fetch(:filename)
      assert_equal output, result.fetch(:output)
      assert_equal 'dump-bytes', File.read(output)
      assert_equal 1, restic.write_dump_calls.size
      assert_equal 'latest-database-snapshot', restic.write_dump_calls.first.fetch(:snapshot)
      assert_equal false, restic.write_dump_calls.first.fetch(:overwrite)
    end
  end

  def test_dump_database_reads_a_stored_dump_when_the_source_is_unavailable
    Dir.mktmpdir do |dir|
      config_dir = File.join(dir, 'config')
      FileUtils.mkdir_p(config_dir)
      missing_sqlite = File.join(dir, 'missing.sqlite3')
      output = File.join(dir, 'out.sqlite3')
      File.write(
        File.join(config_dir, 'kamal-backup.yml'),
        <<~YAML
          app: test-app
          databases:
            - name: app
              adapter: sqlite
              path: #{missing_sqlite}
            - name: other
              adapter: postgres
              url:
                secret: OTHER_DATABASE_URL
          restic:
            repository: /tmp/restic-repo
            password: restic-secret
        YAML
      )
      restic = FakeRestic.new
      restic.database_file_path = 'databases/test-app/app/sqlite.sqlite3'
      app = KamalBackup::App.new(
        config: KamalBackup::Config.new(env: {}, cwd: dir, load_project_defaults: false),
        restic: restic
      )

      result = app.dump_database(snapshot: 'latest', database_name: 'app', output_path: output)

      refute_path_exists missing_sqlite
      assert_equal 'databases/test-app/app/sqlite.sqlite3', result.fetch(:filename)
      assert_equal output, result.fetch(:output)
      assert_equal 'dump-bytes', File.read(output)
    end
  end

  def test_locate_database_dump_skips_credential_validation_when_requested
    Dir.mktmpdir do
      restic = FakeRestic.new
      restic.database_file_path = '/databases/test-app/app/postgres.pgdump'

      app = KamalBackup::App.new(
        env: {
          'APP_NAME' => 'test-app',
          'RESTIC_REPOSITORY' => '/tmp/restic-repo',
          'DATABASE_ADAPTER' => 'postgres',
          'DATABASE_URL' => 'postgres://app@postgres:5432/app_production'
        },
        restic: restic,
        database: FakeDatabase.new(adapter_name: 'postgres')
      )

      located = app.locate_database_dump(snapshot: 'latest', validate_credentials: false)

      assert_equal 'latest-database-snapshot', located.fetch(:snapshot)
      assert_equal '/databases/test-app/app/postgres.pgdump', located.fetch(:filename)
      assert_equal 'pgdump', located.fetch(:dump_extension)
    end
  end

  def test_dump_database_requires_an_output_path_or_io
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: FakeRestic.new,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.dump_database(snapshot: 'latest')
      end

      assert_includes error.message, 'output path is required'
    end
  end

  def test_dump_database_requires_the_output_directory_to_exist
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: FakeRestic.new,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.dump_database(snapshot: 'latest', output_path: File.join(dir, 'missing', 'out.sqlite3'))
      end

      assert_includes error.message, 'output path directory does not exist'
    end
  end

  def test_dump_database_can_write_to_an_io
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      restic = FakeRestic.new
      io = StringIO.new

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: restic,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      result = app.dump_database(snapshot: 'latest', io: io)

      assert_equal 'io', result.fetch(:output)
      assert_equal 'dump-bytes', io.string
      assert_equal 1, restic.pipe_dump_calls.size
    end
  end

  def test_dump_database_rejects_a_directory_output_path
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: FakeRestic.new,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.dump_database(snapshot: 'latest', output_path: dir)
      end

      assert_includes error.message, 'output path must be a file, not a directory'
    end
  end

  def test_dump_database_rejects_a_trailing_slash_output_path
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: FakeRestic.new,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.dump_database(snapshot: 'latest', output_path: "#{dir}/")
      end

      assert_includes error.message, 'output path must be a file, not a directory'
    end
  end

  def test_dump_database_warns_when_the_extension_does_not_match
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      output = File.join(dir, 'out.sql')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: FakeRestic.new,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      _, err = capture_io do
        app.dump_database(snapshot: 'latest', output_path: output)
      end

      assert_path_exists output
      assert_includes err, 'warning: output path has ".sql"; expected ".sqlite3"'
    end
  end

  def test_dump_database_does_not_warn_for_the_expected_extension
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      output = File.join(dir, 'out.sqlite3')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: FakeRestic.new,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      _, err = capture_io do
        app.dump_database(snapshot: 'latest', output_path: output)
      end

      refute_includes err, 'warning: output path has'
    end
  end

  def test_dump_database_raises_when_the_snapshot_has_no_database_file
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)
      restic = FakeRestic.new
      restic.database_file_path = nil

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: restic,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.dump_database(snapshot: 'latest', output_path: File.join(dir, 'out.sqlite3'))
      end

      assert_includes error.message, 'could not find database backup file'
    end
  end

  def test_dump_database_requires_a_name_when_several_databases_are_configured
    Dir.mktmpdir do |dir|
      config_dir = File.join(dir, 'config')
      FileUtils.mkdir_p(config_dir)
      File.write(
        File.join(config_dir, 'kamal-backup.yml'),
        <<~YAML
          app: multi
          databases:
            - name: app
              adapter: postgres
              url: postgres://multi@postgres:5432/multi_production
            - name: queue
              adapter: postgres
              url: postgres://multi@postgres:5432/multi_queue_production
          restic:
            repository: /tmp/restic-repo
            password: restic-secret
        YAML
      )

      app = KamalBackup::App.new(
        config: KamalBackup::Config.new(env: {}, cwd: dir),
        restic: FakeRestic.new
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.dump_database(snapshot: 'latest', output_path: File.join(dir, 'out.pgdump'))
      end

      assert_includes error.message, 'multiple databases configured (app, queue)'
    end
  end

  def test_dump_database_rejects_an_unknown_database_name
    Dir.mktmpdir do |dir|
      db = File.join(dir, 'app.sqlite3')
      files = File.join(dir, 'storage')
      File.write(db, '')
      FileUtils.mkdir_p(files)

      app = KamalBackup::App.new(
        env: base_env(
          'DATABASE_ADAPTER' => 'sqlite',
          'SQLITE_DATABASE_PATH' => db,
          'BACKUP_PATHS' => files
        ),
        restic: FakeRestic.new,
        database: FakeDatabase.new(adapter_name: 'sqlite')
      )

      error = assert_raises(KamalBackup::ConfigurationError) do
        app.dump_database(snapshot: 'latest', database_name: 'missing', output_path: File.join(dir, 'out.sqlite3'))
      end

      assert_includes error.message, 'database "missing" is not configured; configured names: app'
    end
  end

  private

  def two_backup_runs
    database_tags = ['kamal-backup', 'app:demo', 'type:database', 'database:app', 'adapter:sqlite']
    database_tags_pg = database_tags[0..3] + ['adapter:postgres']
    files_tags = ['kamal-backup', 'app:demo', 'type:files', 'path:storage']
    [
      ['database-1', database_tags, '2026-09-20T02:00:00Z'],
      ['pg-database-1', database_tags_pg, '2026-09-20T02:00:01Z'],
      ['files-1', files_tags, '2026-09-20T02:00:05Z'],
      ['database-2', database_tags, '2026-09-21T02:00:00Z'],
      ['pg-database-2', database_tags_pg, '2026-09-21T02:00:01Z'],
      ['files-2', files_tags, '2026-09-21T02:00:05Z']
    ].map do |short_id, tags, time|
      { 'id' => "#{short_id}-full", 'short_id' => short_id, 'hostname' => 'demo-backup', 'tags' => tags, 'time' => time }
    end
  end

  def r2_overlap_app(dir, repository, destination, rclone, extra_env = {})
    db = File.join(dir, 'app.sqlite3')
    File.write(db, '')
    env = base_env(
      'RESTIC_REPOSITORY' => repository,
      'SQLITE_DATABASE_PATH' => db,
      'BACKUP_PATHS' => dir,
      'KAMAL_BACKUP_STATE_DIR' => File.join(dir, 'state'),
      'R2_SYNC_SOURCE' => 'kamalbackupr2:production',
      'R2_SYNC_DESTINATION' => destination,
      'RCLONE_CONFIG_KAMALBACKUPR2_ACCESS_KEY_ID' => 'r2-id',
      'RCLONE_CONFIG_KAMALBACKUPR2_SECRET_ACCESS_KEY' => 'r2-secret'
    ).merge(extra_env).compact
    KamalBackup::App.new(
      env: env,
      restic: FakeRestic.new,
      database: FakeDatabase.new,
      rclone: rclone
    )
  end

  def r2_command_app(dir, extra_env = {})
    r2_overlap_app(dir, 's3:s3.amazonaws.com/elsewhere/restic', 'kamalbackups3:my-backups/r2', nil,
                   { 'RCLONE_CONFIG_KAMALBACKUPR2_SECRET_ACCESS_KEY' => 'r2-secret-value' }.merge(extra_env))
  end

  def with_rclone_command(dir, scenario)
    bin_dir = File.join(dir, 'bin')
    log = File.join(dir, 'rclone.log')
    FileUtils.mkdir_p(bin_dir)
    File.write(File.join(bin_dir, 'rclone'), <<~RUBY)
      #!#{RbConfig.ruby} --disable-gems
      scenario = #{scenario.inspect}
      File.open(#{log.inspect}, 'a') { |file| file.puts ARGV.join(' ') }
      if ARGV.first == 'sync'
        warn 'ERROR : r2-secret-value'
        exit scenario.fetch('sync_exit', 0)
      end
      sleep scenario.fetch('sleep', 0)
      abort 'AccessDenied' if scenario['fail'] == ARGV.last
      kind = if ARGV.include?('--max-depth') then 'folder' elsif ARGV.include?('--include') then 'tree' else 'any' end
      puts scenario.fetch(kind, {}).fetch(ARGV.last, [])
    RUBY
    FileUtils.chmod('+x', File.join(bin_dir, 'rclone'))
    previous_path = ENV['PATH']
    ENV['PATH'] = "#{bin_dir}#{File::PATH_SEPARATOR}#{previous_path}"
    yield
    File.exist?(log) ? File.readlines(log, chomp: true) : []
  ensure
    ENV['PATH'] = previous_path if previous_path
  end

  def fake_rclone(calls, listings = {})
    lambda do |spec|
      calls << spec.argv
      listings.fetch(spec.argv.last.delete_prefix('kamalbackups3:'), []).join("\n") if spec.argv[1] == 'lsf'
    end
  end

  def fake_tree_rclone(calls, listings)
    lambda do |spec|
      calls << spec.argv
      listings.fetch(spec.argv.last, []).join("\n") if spec.argv[1] == 'lsf' && !spec.argv.include?('--max-depth')
    end
  end

  def fake_mirror_rclone(calls, listings)
    lambda do |spec|
      calls << spec.argv
      command, source, destination = spec.argv[1, 3]
      if command == 'sync'
        listings.reject! { |remote, _| remote == destination || remote.start_with?("#{destination}/") }
        listings[destination] = listings.fetch(source, [])
        nil
      elsif command == 'lsf' && !spec.argv.include?('--max-depth')
        remote = spec.argv.last
        listings.flat_map do |key, names|
          next names if key == remote
          next [] unless key.start_with?("#{remote}/")

          names.map { |name| "#{key.delete_prefix("#{remote}/")}/#{name}" }
        end.join("\n")
      end
    end
  end

  def r2_sync_calls(calls)
    calls.reject { |argv| argv[1] == 'lsf' }
  end

  def r2_listed_paths(calls)
    calls.select { |argv| argv[1] == 'lsf' && argv.include?('--include') }.map(&:last)
  end
end
