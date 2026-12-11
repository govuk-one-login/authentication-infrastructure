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

  # execution_id => { pipeline_name:, start_time:, client:, tracked_at: }
  in_progress_executions = Concurrent::Map.new

  Thread.new do
    backfill_history(aws_client_factory, groups_config, history_store)
  rescue StandardError => e
    puts "Backfill thread failed: #{e.message}"
  end if PipelineHistoryStore::TABLE_NAME

  task = Concurrent::TimerTask.new(execution_interval: 30, run_now: true) do
    groups_config.each do |_group_name, group_config|
      client = aws_client_factory.call(group_config["role_arn"])
      pipeline_names = group_config["pipelines"]

      pipeline_names.each do |pipeline|
        state = client.get_pipeline_state({
          name: pipeline,
        })

        executions = client.list_pipeline_executions({
          pipeline_name: pipeline,
          max_results: 5,
        })

        latest_execution_summary = executions.pipeline_execution_summaries
                                             .sort_by(&:start_time)
                                             .reverse
                                             .first

        latest_id = latest_execution_summary.pipeline_execution_id
        latest = client.get_pipeline_execution({
          pipeline_name: pipeline,
          pipeline_execution_id: latest_id,
        })

        viewdata = generate_pipeline_viewdata(state, latest.pipeline_execution, latest_execution_summary.start_time, group_config["role_arn"], latest_execution_summary.status)

        pipelines_map[viewdata.name] = viewdata

        if viewdata.is_running?
          in_progress_executions[latest_id] = {
            pipeline_name: pipeline,
            start_time: latest_execution_summary.start_time,
            client: client,
            tracked_at: Time.now,
          }
        else
          history_store.save(viewdata)
          in_progress_executions.delete(latest_id)
        end
      rescue StandardError => e
        puts "Error processing pipeline #{pipeline}: #{e.message}"
      end
    end

    # Check previously in-progress executions that may have since completed
    in_progress_executions.each_pair do |execution_id, meta|
      begin
        # Drop stale entries that have been tracked for over 2 hours (pipeline likely stuck or app restarted)
        if Time.now - meta[:tracked_at] > 7200
          puts "Dropping stale in-progress tracking for execution #{execution_id}"
          in_progress_executions.delete(execution_id)
          next
        end

        full_exec = meta[:client].get_pipeline_execution({
          pipeline_name: meta[:pipeline_name],
          pipeline_execution_id: execution_id,
        })
        status = full_exec.pipeline_execution.status.to_s
        next unless PipelineHistoryStore::TERMINAL_STATUSES.include?(status)

        history_store.save_execution(
          pipeline_name: meta[:pipeline_name],
          execution: full_exec.pipeline_execution,
          start_time: meta[:start_time]
        )
        in_progress_executions.delete(execution_id)
      rescue StandardError => e
        puts "Error checking in-progress execution #{execution_id}: #{e.message}"
      end
    end
  end

  task.execute

  pipelines_map
end

def backfill_history(aws_client_factory, groups_config, history_store)
  groups_config.each do |_group_name, group_config|
    client = aws_client_factory.call(group_config["role_arn"])

    group_config["pipelines"].each do |pipeline|
      executions = client.list_pipeline_executions({ pipeline_name: pipeline })

      executions.pipeline_execution_summaries.each do |exec_summary|
        next unless PipelineHistoryStore::TERMINAL_STATUSES.include?(exec_summary.status.to_s)
        next if history_store.exists?(pipeline, exec_summary.pipeline_execution_id)

        full_exec = client.get_pipeline_execution({
          pipeline_name: pipeline,
          pipeline_execution_id: exec_summary.pipeline_execution_id,
        })
        history_store.save_execution(
          pipeline_name: pipeline,
          execution: full_exec.pipeline_execution,
          start_time: exec_summary.start_time
        )
      rescue StandardError => e
        puts "Error backfilling #{pipeline} execution #{exec_summary.pipeline_execution_id}: #{e.message}"
      end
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
