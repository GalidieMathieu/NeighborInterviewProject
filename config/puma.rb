# config/puma.rb
max_threads_count = Integer(ENV.fetch('MAX_THREADS', 5))
min_threads_count = Integer(ENV.fetch('MIN_THREADS', max_threads_count))
threads min_threads_count, max_threads_count

port        ENV.fetch('PORT', 4567)
environment ENV.fetch('RACK_ENV', 'production')

workers Integer(ENV.fetch('WEB_CONCURRENCY', 0))
preload_app!
