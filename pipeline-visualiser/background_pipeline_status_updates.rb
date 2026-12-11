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
        history_store.save(viewdata)

        # Save any other terminal executions that aren't the latest (only when history store is available)
        next unless PipelineHistoryStore::TABLE_NAME
        executions.pipeline_execution_summaries.each do |exec_summary|
          next if exec_summary.pipeline_execution_id == latest_id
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
          puts "Error saving history for #{pipeline} execution #{exec_summary.pipeline_execution_id}: #{e.message}"
        end
      rescue StandardError => e
        puts "Error processing pipeline #{pipeline}: #{e.message}"
      end
    end
  end

  task.execute

  pipelines_map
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
