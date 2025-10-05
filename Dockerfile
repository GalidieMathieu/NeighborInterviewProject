# Dockerfile
FROM ruby:3.4-alpine

WORKDIR /app
RUN apk add --no-cache build-base

COPY Gemfile Gemfile.lock* ./
RUN bundle install --without development test

COPY . .

ENV RACK_ENV=production
ENV PORT=8080
ENV LISTINGS_PATH=/app/listings.json

EXPOSE 8080
CMD ["bundle","exec","puma","-C","config/puma.rb"]
