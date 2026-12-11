require "concurrent/timer_task"
require "concurrent/map"

require_relative "lib/models/artifact_revision"
require_relative "lib/models/pipeline_group"
require_relative "lib/models/pipeline_stage"
require_relative "lib/models/pipeline_summary"
require_relative "lib/pipeline_history_store"

def start_background_pipeline_status_updater(aws_client_factory, groups_config)
  pipelines_map = Concurrent::Map.new
  history_store = PipelineHistoryStore.new

  # pipeline_name => last known execution_id, used to skip unchanged pipelines
  last_known_execution_ids = Concurrent::Map.new

  Thread.new do
    backfill_history(aws_client_factory, groups_config, history_store)
  rescue StandardError => e
    puts "Backfill thread failed: #{e.message}"
  end if PipelineHistoryStore::TABLE_NAME

  task = Concurrent::TimerTask.new(execution_interval: 30, run_now: true) do
    groups_config.each do |_group_name, group_config|
      client = aws_client_factory.call(group_config["role_arn"])

      group_config["pipelines"].each do |pipeline|
        state = with_throttle_retry { client.get_pipeline_state({ name: pipeline }) }

        # Derive execution ID and status directly from stage states — avoids list_pipeline_executions
        # on every tick when nothing has changed
        current_execution_id = state.stage_states
                                    .map { |s| s.latest_execution&.pipeline_execution_id }
                                    .compact
                                    .first

        previous_id = last_known_execution_ids[pipeline]
        is_new_or_changed = current_execution_id != previous_id

        # Always fetch full execution on first poll or when execution ID changes
        if is_new_or_changed || pipelines_map[pipeline].nil?
          executions = with_throttle_retry do
            client.list_pipeline_executions({ pipeline_name: pipeline, max_results: 5 })
          end

          latest_execution_summary = executions.pipeline_execution_summaries
                                               .sort_by(&:start_time)
                                               .reverse
                                               .first

          latest_id = latest_execution_summary.pipeline_execution_id
          latest = with_throttle_retry do
            client.get_pipeline_execution({ pipeline_name: pipeline, pipeline_execution_id: latest_id })
          end

          viewdata = generate_pipeline_viewdata(state, latest.pipeline_execution, latest_execution_summary.start_time, group_config["role_arn"], latest_execution_summary.status)
          pipelines_map[viewdata.name] = viewdata
          last_known_execution_ids[pipeline] = latest_id

          history_store.save(viewdata) unless viewdata.is_running?
        else
          # Execution unchanged — refresh state (stage statuses, running duration) without extra API calls
          existing = pipelines_map[pipeline]
          if existing&.is_running?
            executions = with_throttle_retry do
              client.list_pipeline_executions({ pipeline_name: pipeline, max_results: 1 })
            end
            latest_execution_summary = executions.pipeline_execution_summaries.first
            latest_id = latest_execution_summary.pipeline_execution_id
            latest = with_throttle_retry do
              client.get_pipeline_execution({ pipeline_name: pipeline, pipeline_execution_id: latest_id })
            end
            viewdata = generate_pipeline_viewdata(state, latest.pipeline_execution, latest_execution_summary.start_time, group_config["role_arn"], latest_execution_summary.status)
            pipelines_map[viewdata.name] = viewdata

            unless viewdata.is_running?
              history_store.save(viewdata)
              last_known_execution_ids[pipeline] = latest_id
            end
          end
        end

        sleep(0.1)
      rescue StandardError => e
        puts "Error processing pipeline #{pipeline}: #{e.message}"
      end
    end
  end

  task.execute

  pipelines_map
end

def with_throttle_retry(max_attempts: 3)
  attempts = 0
  begin
    attempts += 1
    yield
  rescue Aws::CodePipeline::Errors::ThrottlingException => e
    raise e if attempts >= max_attempts
    sleep(2 ** attempts)
    retry
  end
end

def backfill_history(aws_client_factory, groups_config, history_store)
  groups_config.each do |_group_name, group_config|
    client = aws_client_factory.call(group_config["role_arn"])

    group_config["pipelines"].each do |pipeline|
      executions = with_throttle_retry { client.list_pipeline_executions({ pipeline_name: pipeline, max_results: 20 }) }

      executions.pipeline_execution_summaries.each do |exec_summary|
        next unless PipelineHistoryStore::TERMINAL_STATUSES.include?(exec_summary.status.to_s)
        next if history_store.exists?(pipeline, exec_summary.pipeline_execution_id)

        full_exec = with_throttle_retry do
          client.get_pipeline_execution({
            pipeline_name: pipeline,
            pipeline_execution_id: exec_summary.pipeline_execution_id,
          })
        end
        history_store.save_execution(
          pipeline_name: pipeline,
          execution: full_exec.pipeline_execution,
          start_time: exec_summary.start_time
        )
        sleep(0.2)
      rescue StandardError => e
        puts "Error backfilling #{pipeline} execution #{exec_summary.pipeline_execution_id}: #{e.message}"
      end
      sleep(0.5)
    rescue StandardError => e
      puts "Error backfilling pipeline #{pipeline}: #{e.message}"
    end
  end
end

def generate_pipeline_viewdata(state, execution, last_start_time, gds_cli_role, authoritative_status = nil)
  summary = PipelineSummary.new(state, execution, last_start_time, authoritative_status)
  summary.gds_cli_role = gds_cli_role

  summary.artifacts = execution.artifact_revisions.map { |artifact| generate_artifact_viewdata(artifact) }
  summary.stages = state.stage_states.map { |stage| generate_stage_viewdata(stage, summary.execution_id) }

  summary
end

def generate_artifact_viewdata(artifact)
  ArtifactRevision.new(artifact)
end

def generate_stage_viewdata(stage, current_execution_id)
  PipelineStage.new(stage, current_execution_id)
end
