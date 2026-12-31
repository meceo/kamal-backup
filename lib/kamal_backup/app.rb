# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'time'
require 'tmpdir'
require_relative 'command'
require_relative 'config'
require_relative 'databases/base'
require_relative 'databases/mysql'
require_relative 'databases/postgres'
require_relative 'databases/sqlite'
require_relative 'evidence'
require_relative 'redactor'
require_relative 'restic'
require_relative 'scheduler'
require_relative 'schema'

module KamalBackup
  class App
    FRESH_BACKUP_GRACE_SECONDS = 5

    attr_reader :config, :redactor

    def initialize(env: ENV, config: nil, redactor: nil, restic: nil, database: nil, rclone: nil)
      @config = config || Config.new(env: env)
      @redactor = redactor || Redactor.new(env: @config.env)
      @restic = restic
      @database = database
      @rclone = rclone
    end

    def backup(force: false)
      started_at = Time.now.utc
      config.validate_backup(require_secrets: config.backup_enabled? || force)
      return disabled_backup_result(started_at) unless config.backup_enabled? || force
      return skipped_backup_result(started_at) unless force || backup_due?(started_at)

      restic.ensure_repository
      databases.each { |database| backup_database(database) }
      restic.backup_paths(config.backup_paths, tags: ['type:files'])

      restic.prune if config.forget_after_backup?

      restic.check if config.check_after_backup?

      backup_summary(started_at: started_at, finished_at: Time.now.utc).tap do |summary|
        validate_fresh_backup_summary!(summary, started_at: started_at)
        write_last_backup(summary)
        sync_r2 if config.value('R2_SYNC_SOURCE')
      end
    end

    def validate(check_files: true)
      config.validate_backup(check_files: check_files, require_secrets: config.backup_enabled?)
      validate_r2_sync(deadline: monotonic_now + r2_sync_seconds, full: false) if config.backup_enabled? && config.value('R2_SYNC_SOURCE')
      true
    end

    def restore_to_local_machine(snapshot = 'latest')
      validate_local_machine_restore

      build_restore_result('local', snapshot) do |result|
        databases.each { |adapter| validate_local_machine_database_target(adapter) }
        result[:files] = perform_replacement_file_restore(snapshot, production_source: false)
        result[:databases] = perform_database_restores_to_current(snapshot)
      end
    end

    def restore_to_production(snapshot = 'latest')
      validate_production_restore

      build_restore_result('production', snapshot) do |result|
        result[:files] = perform_replacement_file_restore(snapshot, production_source: true)
        result[:databases] = perform_database_restores_to_current(snapshot)
      end
    end

    def drill_on_local_machine(snapshot = 'latest', check_command: nil)
      validate_local_machine_restore

      run_drill('local', snapshot, check_command: check_command) do |result|
        databases.each { |adapter| validate_local_machine_database_target(adapter) }
        result[:files] = perform_replacement_file_restore(snapshot, production_source: false)
        result[:databases] = perform_database_restores_to_current(snapshot)
      end
    end

    def drill_on_production(snapshot = 'latest', database_name: nil, sqlite_path: nil, file_target: '/restore/files',
                            check_command: nil)
      validate_production_drill(file_target, database_name, sqlite_path)

      run_drill('production', snapshot, check_command: check_command) do |result|
        result[:files] = perform_file_restore(snapshot, target: file_target)
        result[:databases] = databases.map do |adapter|
          perform_database_restore_to_scratch(
            snapshot,
            adapter: adapter,
            database_name: database_name,
            sqlite_path: sqlite_path
          )
        end
      end
    end

    def locate_database_dump(snapshot: 'latest', database_name: nil, validate_credentials: true)
      if validate_credentials
        config.validate_restic
      else
        config.required_app_name
        unless config.restic_repository || config.restic_repository_file
          raise ConfigurationError,
                'RESTIC_REPOSITORY or RESTIC_REPOSITORY_FILE is required to dump from the backup accessory'
        end
      end

      # Dump reads a stored snapshot. It needs the selected database's name and
      # adapter, not live connection secrets or the current SQLite file.
      raise ConfigurationError, 'databases must contain at least one database' if databases.empty?

      adapter = select_database(database_name)
      resolved_snapshot = resolve_snapshot(snapshot, tags: database_snapshot_tags(adapter))
      database = database_config_name(adapter)
      filename = restic.database_file(
        resolved_snapshot,
        adapter.adapter_name,
        database_name: database
      )
      raise ConfigurationError, "could not find database backup file in snapshot #{resolved_snapshot}" unless filename

      {
        snapshot: resolved_snapshot,
        database: database,
        adapter: adapter.adapter_name,
        filename: filename,
        dump_extension: adapter.dump_extension
      }
    end

    def dump_database(snapshot: 'latest', database_name: nil, output_path: nil, io: nil, overwrite: false)
      located = locate_database_dump(snapshot: snapshot, database_name: database_name)

      if output_path
        expanded = require_dump_output_path!(output_path)
        warn_dump_extension!(expanded, located.fetch(:dump_extension))
        restic.write_dump_to_path(
          located.fetch(:snapshot),
          located.fetch(:filename),
          expanded,
          overwrite: overwrite
        )
        located.merge(output: expanded)
      elsif io
        restic.pipe_dump_to_io(located.fetch(:snapshot), located.fetch(:filename), io)
        located.merge(output: 'io')
      else
        raise ConfigurationError, 'output path is required; pass -o PATH'
      end
    end

    def require_dump_output_path!(output_path)
      path = output_path.to_s.strip
      raise ConfigurationError, 'output path is required; pass -o PATH' if path.empty?
      raise ConfigurationError, 'output path must be a file, not a directory' if path.end_with?('/', '\\')

      expanded = File.expand_path(path)
      raise ConfigurationError, "output path must be a file, not a directory: #{expanded}" if File.directory?(expanded)

      parent = File.dirname(expanded)
      raise ConfigurationError, "output path directory does not exist: #{parent}" unless File.directory?(parent)

      expanded
    end

    def warn_dump_extension!(output_path, expected_extension)
      expected = ".#{expected_extension}"
      actual = File.extname(output_path.to_s)
      return if actual.casecmp?(expected)

      actual_label = actual.empty? ? 'no extension' : actual.inspect
      warn("warning: output path has #{actual_label}; expected #{expected.inspect} for this database dump")
    end

    def snapshots
      config.validate_restic
      restic.snapshots.stdout
    end

    def check
      config.validate_restic
      restic.check.stdout
    end

    def unlock
      config.validate_restic
      restic.unlock.stdout
    end

    def prune
      config.validate_backup(check_files: false, require_secrets: false)
      restic.prune
    end

    def evidence
      config.validate_restic
      Evidence.new(config, restic: restic, redactor: redactor).to_json
    end

    def schedule
      config.validate_backup(require_secrets: config.backup_enabled?)
      Scheduler.new(config) { backup(force: true) }.run
    end

    private

    def backup_database(database)
      database.backup(restic)
    rescue CommandError => e
      raise CommandError.new(
        "database backup failed for #{database_config_name(database)}: #{e.message}",
        command: e.command,
        status: e.status,
        stdout: e.stdout,
        stderr: e.stderr
      )
    end

    def backup_due?(now)
      due_at = next_backup_at
      due_at.nil? || now >= due_at
    end

    def disabled_backup_result(now)
      Schema.record(
        kind: 'backup_result',
        status: 'skipped',
        reason: 'disabled',
        last_backup_at: last_backup_finished_at&.iso8601,
        next_backup_at: nil,
        force_command: 'kamal-backup backup --force',
        finished_at: now.iso8601
      )
    end

    def skipped_backup_result(now)
      Schema.record(
        kind: 'backup_result',
        status: 'skipped',
        reason: 'not_due',
        last_backup_at: last_backup_finished_at&.iso8601,
        next_backup_at: next_backup_at&.iso8601,
        force_command: 'kamal-backup backup --force',
        finished_at: now.iso8601
      )
    end

    def next_backup_at
      last_backup_finished_at + config.backup_schedule_seconds if last_backup_finished_at
    end

    def last_backup_finished_at
      @last_backup_finished_at ||= begin
        value = last_backup_record['finished_at']
        value ? Time.parse(value.to_s).utc : nil
      rescue ArgumentError
        nil
      end
    end

    def last_backup_record
      @last_backup_record ||= begin
        JSON.parse(File.read(config.last_backup_path))
      rescue JSON::ParserError, SystemCallError
        {}
      end
    end

    def backup_summary(started_at:, finished_at:)
      Schema.record(
        kind: 'backup_result',
        status: 'ok',
        started_at: started_at.iso8601,
        finished_at: finished_at.iso8601,
        databases: databases.map { |adapter| backup_snapshot_summary(adapter) },
        files: backup_file_snapshot_summary
      )
    end

    def backup_snapshot_summary(adapter)
      snapshot = restic.latest_snapshot(tags: database_snapshot_tags(adapter))
      snapshot_summary(snapshot).merge(
        database: database_config_name(adapter),
        adapter: adapter.adapter_name
      )
    end

    def backup_file_snapshot_summary
      return nil if config.backup_paths.empty?

      snapshot_summary(restic.latest_snapshot(tags: ['type:files']))
    end

    def snapshot_summary(snapshot)
      {
        snapshot: snapshot && (snapshot['short_id'] || snapshot['id']),
        time: snapshot && snapshot['time']
      }
    end

    def validate_fresh_backup_summary!(summary, started_at:)
      stale_databases = summary.fetch(:databases).reject { |entry| fresh_snapshot?(entry, started_at) }

      unless stale_databases.empty?
        names = stale_databases.map { |entry| entry.fetch(:database) }.join(', ')
        raise ConfigurationError, "backup did not create a fresh database snapshot for #{names}"
      end

      files = summary[:files]
      return unless files && !fresh_snapshot?(files, started_at)

      raise ConfigurationError, 'backup did not create a fresh file snapshot'
    end

    def fresh_snapshot?(entry, started_at)
      snapshot_time = Time.parse(entry[:time].to_s)
      snapshot_time >= started_at - FRESH_BACKUP_GRACE_SECONDS
    rescue ArgumentError
      false
    end

    def write_last_backup(result)
      FileUtils.mkdir_p(config.state_dir)
      File.write(config.last_backup_path, JSON.pretty_generate(result))
      @last_backup_record = result.transform_keys(&:to_s)
      @last_backup_finished_at = Time.parse(result.fetch(:finished_at)).utc
    rescue SystemCallError, ArgumentError
      nil
    end

    def build_restore_result(scope, snapshot)
      started_at = Time.now.utc
      result = Schema.record(
        kind: 'restore_result',
        status: 'ok',
        scope: scope,
        requested_snapshot: snapshot,
        started_at: started_at.iso8601,
        finished_at: nil,
        error: nil,
        databases: [],
        files: nil
      )
      yield(result)
      result[:finished_at] = Time.now.utc.iso8601
      result
    end

    def run_drill(scope, snapshot, check_command:)
      started_at = Time.now.utc
      result = Schema.record(
        kind: 'drill_result',
        status: 'ok',
        scope: scope,
        operator: drill_operator,
        requested_snapshot: snapshot,
        started_at: started_at.iso8601,
        finished_at: nil,
        error: nil,
        databases: [],
        files: nil,
        check: nil
      )

      begin
        yield(result)

        if check_command
          result[:check] = run_drill_check(check_command)

          if result[:check][:status] == 'failed'
            result[:status] = 'failed'
            result[:error] = result[:check][:error]
          end
        end
      rescue StandardError => e
        result[:status] = 'failed'
        result[:error] = redactor.redact_string(e.message)
      ensure
        result[:finished_at] = Time.now.utc.iso8601
        write_last_restore_drill(result)
      end

      result
    end

    def drill_operator
      config.value('USER') || config.value('USERNAME')
    end

    def run_drill_check(command)
      result = Command.capture(
        CommandSpec.new(argv: ['sh', '-lc', command]),
        redactor: redactor
      )
      output = result.stdout.empty? ? result.stderr : result.stdout

      {
        status: 'ok',
        command: redactor.redact_string(command),
        output: redactor.redact_string(output.strip)
      }
    rescue CommandError => e
      {
        status: 'failed',
        command: redactor.redact_string(command),
        error: redactor.redact_string(e.message)
      }
    end

    def write_last_restore_drill(payload)
      FileUtils.mkdir_p(config.state_dir)
      File.write(config.last_restore_drill_path, JSON.pretty_generate(payload))
    rescue SystemCallError
      nil
    end

    def perform_database_restores_to_current(snapshot)
      databases.map { |adapter| perform_database_restore_to_current(snapshot, adapter: adapter) }
    end

    def perform_database_restore_to_current(snapshot, adapter:)
      resolved_snapshot = resolve_snapshot(snapshot, tags: database_snapshot_tags(adapter))
      filename = restic.database_file(resolved_snapshot, adapter.adapter_name,
                                      database_name: database_config_name(adapter))

      raise ConfigurationError, "could not find database backup file in snapshot #{resolved_snapshot}" unless filename

      adapter.restore_to_current(restic, resolved_snapshot, filename)
      summarize_database_restore(adapter, resolved_snapshot, filename, adapter.current_target_identifier)
    end

    def perform_database_restore_to_scratch(snapshot, adapter:, database_name:, sqlite_path:)
      target = scratch_database_target(adapter, database_name, sqlite_path)
      resolved_snapshot = resolve_snapshot(snapshot, tags: database_snapshot_tags(adapter))
      filename = restic.database_file(resolved_snapshot, adapter.adapter_name,
                                      database_name: database_config_name(adapter))

      raise ConfigurationError, "could not find database backup file in snapshot #{resolved_snapshot}" unless filename

      adapter.restore_to_scratch(restic, resolved_snapshot, filename, target: target)
      summarize_database_restore(adapter, resolved_snapshot, filename, adapter.scratch_target_identifier(target))
    end

    def scratch_database_target(adapter, database_name, sqlite_path)
      case adapter.adapter_name
      when 'sqlite'
        target = sqlite_path || raise(ConfigurationError, 'scratch SQLite path is required')
        databases.size > 1 ? File.join(target, "#{database_config_name(adapter)}.sqlite3") : target
      else
        target = database_name || raise(ConfigurationError, 'scratch database name is required')
        databases.size > 1 ? "#{target}_#{database_config_name(adapter)}" : target
      end
    end

    def summarize_database_restore(adapter, snapshot, filename, target)
      {
        snapshot: snapshot,
        adapter: adapter.adapter_name,
        filename: filename,
        target: redactor.redact_string(target.to_s)
      }
    end

    def database_snapshot_tags(adapter)
      ['type:database', "database:#{database_config_name(adapter)}", "adapter:#{adapter.adapter_name}"]
    end

    def database_config_name(adapter)
      adapter.config.database_name
    end

    def perform_replacement_file_restore(snapshot, production_source:)
      return nil if config.backup_paths.empty?

      source_paths = production_source ? config.backup_paths : config.local_restore_source_paths
      target_paths = config.backup_paths
      resolved_snapshot = resolve_snapshot(snapshot, tags: ['type:files'])
      Dir.mktmpdir('kamal-backup-restore-') do |stage_dir|
        restic.restore_snapshot(resolved_snapshot, stage_dir)
        replace_target_paths(stage_dir, source_paths: source_paths, target_paths: target_paths)
      end

      {
        snapshot: resolved_snapshot,
        source_paths: source_paths,
        target_paths: target_paths.map { |path| File.expand_path(path) }
      }
    end

    def replace_target_paths(stage_dir, source_paths:, target_paths:)
      path_pairs = source_paths.zip(target_paths)
      validate_replacement_paths(stage_dir, path_pairs)

      path_pairs.each do |source_path, target_path|
        replace_target_path(stage_dir, source_path, target_path)
      end
    end

    def validate_replacement_paths(stage_dir, path_pairs)
      path_pairs.each do |source_path, target_path|
        source = staged_backup_path(stage_dir, source_path)
        raise ConfigurationError, "restored file snapshot is missing #{source_path}" unless File.exist?(source)

        ensure_writable_restore_target(target_path)
      end
    end

    def replace_target_path(stage_dir, source_path, target_path)
      source = staged_backup_path(stage_dir, source_path)
      target = File.expand_path(target_path)

      raise ConfigurationError, "restored file snapshot is missing #{source_path}" unless File.exist?(source)

      if File.directory?(source) && File.directory?(target) && !File.symlink?(target)
        replace_directory_contents(source, target)
      else
        FileUtils.remove_entry(target) if File.exist?(target) || File.symlink?(target)
        FileUtils.mkdir_p(File.dirname(target))
        FileUtils.mv(source, target)
      end
    rescue Errno::EACCES, Errno::EPERM, Errno::EROFS => e
      raise ConfigurationError, "cannot restore files to #{target}: target must be writable (#{e.message})"
    end

    def ensure_writable_restore_target(target_path)
      target = File.expand_path(target_path)
      return unless File.directory?(target) && !File.symlink?(target)

      Dir.mktmpdir('.kamal-backup-write-test-', target) {}
    rescue Errno::EACCES, Errno::EPERM, Errno::EROFS => e
      raise ConfigurationError, "cannot restore files to #{target}: target must be writable (#{e.message})"
    end

    def replace_directory_contents(source, target)
      Dir.children(target).each { |entry| FileUtils.remove_entry(File.join(target, entry)) }
      Dir.children(source).each { |entry| FileUtils.mv(File.join(source, entry), target) }
    end

    def staged_backup_path(stage_dir, path)
      File.join(stage_dir, path.to_s.sub(%r{\A/+}, ''))
    end

    def perform_file_restore(snapshot, target:)
      return nil if config.backup_paths.empty?

      resolved_snapshot = resolve_snapshot(snapshot, tags: ['type:files'])
      validated_target = config.validate_file_restore_target(target)
      restic.restore_snapshot(resolved_snapshot, validated_target)

      {
        snapshot: resolved_snapshot,
        target: validated_target
      }
    end

    def validate_local_machine_restore
      config.validate_restic
      config.validate_database_backup
      config.validate_local_machine_restore
    end

    def validate_production_restore
      config.validate_restic
      config.validate_database_backup
      config.validate_backup_paths
      # Check writability up front. This used to be discovered only after
      # restic had pulled the entire file snapshot, so a read-only mount cost a
      # full download before failing — the wrong moment to learn about it.
      config.backup_paths.each { |path| ensure_writable_restore_target(path) }
    end

    def validate_production_drill(file_target, database_name, sqlite_path)
      config.validate_restic
      config.validate_database_backup
      config.validate_file_restore_target(file_target) if config.backup_paths.any?

      databases.each do |adapter|
        case adapter.adapter_name
        when 'sqlite'
          raise ConfigurationError, 'scratch SQLite path is required' if sqlite_path.to_s.strip.empty?
        else
          raise ConfigurationError, 'scratch database name is required' if database_name.to_s.strip.empty?
        end
      end
    end

    def validate_local_machine_database_target(adapter)
      config.validate_local_database_restore_target(adapter.current_target_identifier)
    end

    def sync_r2
      started = monotonic_now
      deadline = started + r2_sync_seconds
      source = validate_r2_sync(deadline: deadline, scan_deadline: started + config.backup_schedule_seconds)
      refuse_to_empty_the_mirror!(source, deadline)
      seconds = (deadline - monotonic_now).ceil
      raise r2_out_of_time unless seconds.positive?

      record_r2_mirror(source, r2_destination_segments)
      rclone_sync(source, seconds)
    rescue CommandError => e
      raise CommandError.new("#{R2_MIRROR_FAILED}#{e.message}",
                             command: e.command, status: e.status, stdout: e.stdout, stderr: e.stderr)
    rescue ConfigurationError => e
      raise ConfigurationError, "#{R2_MIRROR_FAILED}#{e.message}"
    end

    def rclone_sync(source, seconds)
      r2_rclone(['sync', source, config.required_value('R2_SYNC_DESTINATION'), '--max-duration', "#{seconds}s",
                 '--retries', '1', '--update', '--use-server-modtime'])
    rescue CommandError => e
      tail = e.stderr.lines.last(R2_SYNC_ERROR_LINES).join
      reason = if e.status == RCLONE_DURATION_EXCEEDED
                 "rclone sync stopped at its #{seconds}s limit, half the backup schedule less the checks before it; " \
                   'the next backup tries again'
               elsif e.status
                 "rclone sync failed (#{e.status})"
               else
                 'rclone sync was stopped by a signal, for example when it ran out of memory'
               end
      output = tail.strip.empty? ? '' : "; last rclone output:\n#{tail}"
      raise CommandError.new("#{reason}#{output}", command: e.command, status: e.status, stdout: '', stderr: tail)
    end

    def validate_r2_sync(deadline: nil, scan_deadline: deadline, full: true)
      config.validate_r2
      source = config.value('R2_SYNC_SOURCE')
      raise ConfigurationError, 'R2_SYNC_SOURCE must be kamalbackupr2:bucket' unless r2_source_valid?(source)

      destination = r2_destination_segments
      refuse_another_source_for_the_mirror!(source, destination, deadline)
      (1..destination.size).each { |depth| r2_refuse_repository_in!(destination.first(depth).join('/'), RESTIC_FOLDER_FILTERS, deadline) }
      return source if !full || r2_checked?(source, destination)

      if (location = r2_restic_repository(source, RESTIC_TREE_FILTERS, deadline: scan_deadline))
        raise ConfigurationError, "r2 bucket holds a restic repository at #{location}; the mirror does not copy restic repositories"
      end

      r2_refuse_repository_in!(destination.join('/'), RESTIC_TREE_FILTERS, scan_deadline)
      record_r2_checked(source, destination)
      if deadline && monotonic_now >= deadline
        raise ConfigurationError, 'the first full check of both buckets finished after the sync limit, half the backup ' \
                                  'schedule; the next backup syncs'
      end

      source
    end

    def r2_refuse_repository_in!(path, filters, deadline)
      repository = r2_restic_repository("kamalbackups3:#{path}", filters, deadline: deadline)
      raise ConfigurationError, "r2 destination overlaps the restic repository at #{repository}; use separate prefixes" if repository
    end

    def r2_check_path
      File.join(config.state_dir, 'r2_checked.json')
    end

    def r2_check_record(source, destination)
      {
        'source' => source,
        'endpoint' => config.value('RCLONE_CONFIG_KAMALBACKUPR2_ENDPOINT'),
        'destination' => destination.join('/'),
        'restic_repository' => Digest::SHA256.hexdigest(redactor.redact_string(r2_restic_repository_identity))
      }
    end

    def r2_restic_repository_identity
      return config.restic_repository if config.restic_repository

      path = config.restic_repository_file.to_s
      "#{path}\n#{File.read(path).strip}"
    end

    def r2_checked?(source, destination)
      recorded = JSON.parse(File.read(r2_check_path))
      recorded.is_a?(Hash) && recorded.except('mirrors') == r2_check_record(source, destination)
    rescue SystemCallError, JSON::ParserError
      false
    end

    def record_r2_checked(source, destination)
      write_r2_check_file(r2_check_record(source, destination), r2_recorded_mirrors)
    rescue SystemCallError
      nil
    end

    def record_r2_mirror(source, destination)
      path = destination.join('/')
      recorded = r2_recorded_mirrors
      mirrors = recorded.reject { |other, _| r2_path_within?(other, path) }
      mirrors[path] = { 'source' => source, 'endpoint' => config.value('RCLONE_CONFIG_KAMALBACKUPR2_ENDPOINT') }
      file = r2_check_file
      return if file.key?('mirrors') && mirrors == recorded

      write_r2_check_file(file.except('mirrors'), mirrors)
    end

    def write_r2_check_file(record, mirrors)
      FileUtils.mkdir_p(config.state_dir)
      File.write(r2_check_path, JSON.generate(record.merge('mirrors' => mirrors)))
    rescue SystemCallError
      nil
    end

    def r2_check_file
      recorded = JSON.parse(File.read(r2_check_path))
      recorded.is_a?(Hash) ? recorded : {}
    rescue SystemCallError, JSON::ParserError
      {}
    end

    def r2_recorded_mirrors
      file = r2_check_file
      mirrors = file.fetch('mirrors') { r2_mirror_from_check(file) }
      return {} unless mirrors.is_a?(Hash)

      mirrors.select { |path, record| path.is_a?(String) && record.is_a?(Hash) }
    end

    def r2_mirror_from_check(file)
      return {} unless file['destination'].is_a?(String) && file['source'].is_a?(String)

      { file['destination'] => { 'source' => file['source'], 'endpoint' => file['endpoint'] } }
    end

    def refuse_another_source_for_the_mirror!(source, destination, deadline)
      endpoint = config.value('RCLONE_CONFIG_KAMALBACKUPR2_ENDPOINT')
      path = destination.join('/')
      mirrors = r2_recorded_mirrors
      enclosing = mirrors.keys.select { |other| r2_path_within?(path, other) }.max_by { |other| other.split('/').size }
      mirror, recorded = mirrors.find do |other, record|
        (other == enclosing || r2_path_within?(other, path)) && record.values_at('source', 'endpoint') != [source, endpoint] &&
          r2_any_object?("kamalbackups3:#{other}", deadline)
      end
      return unless mirror

      target = mirror == path ? '' : " into #{path}"
      raise ConfigurationError,
            "the mirror at #{mirror} holds r2 bucket #{r2_source_name(recorded['source'], recorded['endpoint'])}, " \
            "so a sync from #{r2_source_name(source, endpoint)}#{target} would replace its files; check r2.bucket, " \
            "r2.endpoint and r2.destination, or delete #{r2_check_path} if the change is on purpose"
    end

    def r2_path_within?(path, root)
      root_segments = root.split('/')
      path.split('/').first(root_segments.size) == root_segments
    end

    def r2_source_name(source, endpoint)
      [source.to_s.delete_prefix('kamalbackupr2:'), endpoint].compact.join(' at ')
    end

    def refuse_to_empty_the_mirror!(source, deadline)
      r2_time_left!(deadline)
      destination = config.required_value('R2_SYNC_DESTINATION')
      return if r2_any_object?(source, deadline) || !r2_any_object?(destination, deadline)

      raise ConfigurationError,
            "r2 bucket #{source.delete_prefix('kamalbackupr2:')} lists no objects but the mirror at " \
            "#{destination.delete_prefix('kamalbackups3:')} has some, so the sync would empty it; check r2.bucket, " \
            'or empty the mirror yourself if R2 is empty on purpose'
    end

    def r2_any_object?(remote, deadline)
      spec = CommandSpec.new(argv: ['rclone', 'lsf', '-R', '--files-only', remote], env: r2_command_env)
      return !@rclone.call(spec).to_s.strip.empty? if @rclone

      !Command.first_line(spec, redactor: redactor, seconds: deadline && (deadline - monotonic_now)).nil?
    rescue CommandTimeout
      raise r2_out_of_time
    rescue CommandError => e
      return false if e.status == RCLONE_DIRECTORY_NOT_FOUND

      raise
    end

    def r2_source_valid?(source)
      bucket = source.to_s.delete_prefix('kamalbackupr2:')
      source.to_s.start_with?('kamalbackupr2:') && !bucket.empty? && !bucket.include?('/')
    end

    def r2_destination_segments
      destination = config.required_value('R2_SYNC_DESTINATION')
      segments = destination.delete_prefix('kamalbackups3:').split('/')
      unless destination.start_with?('kamalbackups3:') && segments.size >= 2 &&
             segments.none? { |segment| segment.empty? || %w[. ..].include?(segment) }
        raise ConfigurationError, 'R2_SYNC_DESTINATION must be kamalbackups3:bucket/prefix, not a whole bucket'
      end

      segments
    end

    R2_MIRROR_FAILED = 'the backup was recorded, but the r2 mirror failed: '
    RCLONE_DIRECTORY_NOT_FOUND = 3
    RCLONE_DURATION_EXCEEDED = 10
    R2_SYNC_ERROR_LINES = 20
    RESTIC_KEY_FILE = /\A[0-9a-f]{64}\z/
    RESTIC_FOLDER_FILTERS = %w[--max-depth 2 --include /config --include /keys/*].freeze
    RESTIC_TREE_FILTERS = %w[--include config --include keys/*].freeze

    def r2_restic_repository(remote, filters, deadline: nil)
      path = remote.partition(':').last
      names = r2_list(remote, filters, deadline: deadline).map { |name| "#{path}/#{name}" }
      configs = names.filter_map { |name| File.dirname(name) if File.basename(name) == 'config' }
      names.filter_map do |name|
        keys, id = File.split(name)
        root = File.dirname(keys)
        root if File.basename(keys) == 'keys' && id.match?(RESTIC_KEY_FILE) && configs.include?(root)
      end.first
    end

    def r2_list(remote, filters, deadline: nil)
      r2_time_left!(deadline)
      r2_rclone(['lsf', '-R', '--files-only', *filters, remote], log: false, deadline: deadline).stdout.lines.map(&:strip).reject(&:empty?)
    rescue CommandError => e
      return [] if e.status == RCLONE_DIRECTORY_NOT_FOUND

      raise
    end

    def r2_sync_seconds
      [config.backup_schedule_seconds / 2, 1].max
    end

    def r2_time_left!(deadline)
      raise r2_out_of_time if deadline && monotonic_now >= deadline
    end

    def r2_out_of_time
      ConfigurationError.new('r2 checks ran past their time limit, half the backup schedule; set a longer backup.schedule')
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def r2_command_env
      Restic.environment_for(config).select { |key, _| key.start_with?('RCLONE_', 'AWS_') }
    end

    def r2_rclone(args, log: true, deadline: nil)
      spec = CommandSpec.new(argv: ['rclone', *args], env: r2_command_env)
      return CommandResult.new(stdout: @rclone.call(spec).to_s) if @rclone
      return Command.capture(spec, redactor: redactor, log: log) unless deadline

      Command.capture_within(spec, redactor: redactor, seconds: deadline - monotonic_now)
    rescue CommandTimeout
      raise r2_out_of_time
    end

    def restic
      @restic ||= begin
        unless Command.available?('restic')
          raise ConfigurationError,
                'restic is required on PATH for commands that run on this machine. Install restic locally and try again.'
        end

        Restic.new(config, redactor: redactor)
      end
    end

    def databases
      @databases ||= if @database
                       Array(@database)
                     else
                       config.databases.map { |database_config| Databases::Base.build(database_config, redactor: redactor) }
                     end
    end

    def select_database(database_name)
      names = databases.map { |adapter| database_config_name(adapter) }

      unless database_name.to_s.strip.empty?
        return databases.find { |adapter| database_config_name(adapter) == database_name } ||
               raise(
                 ConfigurationError,
                 "database #{database_name.inspect} is not configured; configured names: #{names.join(', ')}"
               )
      end

      return databases.first if databases.one?

      raise ConfigurationError, "multiple databases configured (#{names.join(', ')}); pass --database NAME"
    end

    def resolve_snapshot(argument, tags:)
      if argument == 'latest'
        snapshot = restic.latest_snapshot(tags: tags)

        raise ConfigurationError, "no restic snapshot found for #{tags.join(', ')}" unless snapshot

        snapshot['short_id'] || snapshot['id']
      else
        resolve_explicit_snapshot(argument, tags: tags)
      end
    end

    # Each backup run writes one snapshot per database and then one file
    # snapshot, each with its own ID. An explicit ID names one of them, so the
    # other types come from the same run.
    def resolve_explicit_snapshot(argument, tags:)
      anchor = find_snapshot(argument)
      snapshot = backup_run_for(anchor).find { |candidate| snapshot_tagged?(candidate, tags) }

      unless snapshot
        raise ConfigurationError,
              "the backup containing snapshot #{argument} has no snapshot for #{tags.join(', ')}"
      end

      snapshot['short_id'] || snapshot['id']
    end

    def find_snapshot(argument)
      matches = backup_snapshots.select do |snapshot|
        snapshot['short_id'] == argument || snapshot['id'].to_s.start_with?(argument)
      end

      raise ConfigurationError, "no restic snapshot found for #{argument}" if matches.empty?
      raise ConfigurationError, "snapshot ID #{argument} is ambiguous; use a longer ID" if matches.size > 1

      matches.first
    end

    # Snapshots from one host, in time order, split into backup runs. A run
    # ends after its file snapshot (always written last) or when a database
    # snapshot group repeats, so a run that failed partway stays on its own.
    def backup_run_for(anchor)
      host_snapshots = backup_snapshots.select { |snapshot| snapshot['hostname'] == anchor['hostname'] }
      runs = host_snapshots.sort_by { |snapshot| Time.parse(snapshot.fetch('time')) }.each_with_object([]) do |snapshot, grouped|
        current = grouped.last
        if current.nil? || current.any? { |other| run_boundary?(other, snapshot) }
          grouped << [snapshot]
        else
          current << snapshot
        end
      end

      runs.find { |run| run.include?(anchor) }
    end

    def run_boundary?(earlier, later)
      snapshot_tagged?(earlier, ['type:files']) || snapshot_group(earlier) == snapshot_group(later)
    end

    def snapshot_group(snapshot)
      Array(snapshot['tags']).select { |tag| tag.start_with?('type:', 'database:', 'adapter:') }.sort
    end

    def snapshot_tagged?(snapshot, tags)
      (tags - Array(snapshot['tags'])).empty?
    end

    def backup_snapshots
      @backup_snapshots ||= restic.snapshots_json
    end
  end
end
