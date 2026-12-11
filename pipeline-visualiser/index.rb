require 'activesupport-duration-human_string'
require 'json'
require 'ostruct'
require 'sinatra'
require 'yaml'

require_relative './background_pipeline_status_updates'
require_relative 'lib/ip_authorizer'

require_relative 'lib/aws-sdk-factory/live'
require_relative 'lib/aws-sdk-factory/sso'

require_relative 'lib/views/all_pipelines'
require_relative 'lib/views/group'
require_relative 'lib/pipeline_history_store'

set :public_folder, 'public'
set :bind, '0.0.0.0'

before do
  pass if request.path_info == '/health'
  client_ip = request.env['HTTP_X_FORWARDED_FOR']&.split(',')&.first&.strip || request.ip
  halt 403, 'Access denied. Please connect to VPN to access this service.' unless IPAuthorizer.authorized?(client_ip)
end

get '/health' do
  status 200
end

helpers do
  def slugify(str)
    str.downcase
       .gsub(%r{[ _:/]}, '-')
  end

  def active_page_css_class?(path)
    request.path_info == path ? 'govuk-header__navigation-item--active' : ''
  end
end

is_sso_mode = ENV.fetch('PIPELINE_VISUALISER_SSO_MODE', 'false') == 'true'

config = YAML.safe_load_file('./config.yml')

if is_sso_mode
  sso_clients_by_role = {}
  config['roles'].each do |role|
    next unless role['sso_config']
    sso_clients_by_role[role['sso_config']['sso_account_id'].to_s] = SSOAWSSDKFactory.new_code_pipeline(role['sso_config'])
  end
  aws_client_factory = ->(role_arn) {
    account_id = role_arn.split(':')[4]
    sso_clients_by_role[account_id]
  }
else
  live_clients_by_role = {}
  aws_client_factory = ->(role_arn) {
    live_clients_by_role[role_arn] ||= LiveAWSSDKFactory.new_code_pipeline(role_arn)
  }
end

pipelines_map = start_background_pipeline_status_updater(aws_client_factory, config['groups'])

get '/' do
  groups = []
  config['groups'].each do |k, group_config|
    group_pipelines = group_config['pipelines']
                      .map { |name| pipelines_map.fetch(name, nil) }
                      .reject(&:nil?)
    group = PipelineGroup.new(k, group_pipelines)
    groups << group
  end

  view = AllPipelinesView.new(groups)
  erb :index, locals: { view: }
end

get '/deploying-changes' do
  erb :deploying_changes
end

get '/group/:group_slug' do
  all_groups = config['groups'].to_a
  group = all_groups.find { |grp| params['group_slug'] == slugify(grp[0]) }
  pass if group.nil?

  pipeline_names = group[1]['pipelines']
  pipelines = pipeline_names
              .map { |name| pipelines_map.fetch(name, nil) }
              .reject(&:nil?)

  erb :group, locals: {
    view: Group.new(group[0], pipelines),
    breadcrumbs: {
      'Home' => '/'
    }
  }
end

get '/group/:group_slug/pipeline/:pipeline_slug/history' do
  all_groups = config['groups'].to_a
  group_slugs_to_names = config['groups'].keys.map { |name| [slugify(name), name] }.to_h
  group = all_groups.find { |grp| params['group_slug'] == slugify(grp[0]) }
  pass if group.nil?

  pipeline_slugs_to_names = group[1]['pipelines'].map { |name| [slugify(name), name] }.to_h
  pass unless pipeline_slugs_to_names.keys.include? params['pipeline_slug']

  group_name = group_slugs_to_names[params['group_slug']]
  pipeline_name = pipeline_slugs_to_names[params['pipeline_slug']]

  history = PipelineHistoryStore.new.fetch_history(pipeline_name)

  erb :history, locals: {
    pipeline_name:,
    history:,
    breadcrumbs: {
      'Home' => '/',
      group_name => "/group/#{params['group_slug']}",
      pipeline_name => "/group/#{params['group_slug']}/pipeline/#{params['pipeline_slug']}"
    }
  }
end

get '/group/:group_slug/pipeline/:pipeline_slug' do
  all_groups = config['groups'].to_a
  group_slugs_to_names = config['groups'].keys.map { |name| [slugify(name), name] }.to_h
  group = all_groups.find { |grp| params['group_slug'] == slugify(grp[0]) }
  pass if group.nil?

  pipeline_slugs_to_names = group[1]['pipelines'].map { |name| [slugify(name), name] }.to_h
  pass unless pipeline_slugs_to_names.keys.include? params['pipeline_slug']

  group_name = group_slugs_to_names[params['group_slug']]
  pipeline_name = pipeline_slugs_to_names[params['pipeline_slug']]
  pipeline = pipelines_map[pipeline_name]

  erb :pipeline, locals: {
    pipeline:,
    breadcrumbs: {
      'Home' => '/',
      group_name => "/group/#{params['group_slug']}"
    }
  }
end

not_found do
  erb :not_found
end
