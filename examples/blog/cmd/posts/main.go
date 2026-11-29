package main

import (
	"log"

	"github.com/aws/aws-lambda-go/lambda"

	"github.com/theory-cloud/tabletheory/v7/examples/blog/handlers"
)

func main() {
	handler, err := handlers.NewPostHandler()
	if err != nil {
		log.Fatalf("initialize posts handler: %v", err)
	}
	lambda.Start(handler.HandleRequest)
}
